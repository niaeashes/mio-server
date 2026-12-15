require "sqlite3"
require "json"
require "fileutils"
require "time"
require_relative "urls"

module Mio
  # SQLite store for everything the server keeps (see SCHEMA).
  # One connection shared behind a mutex: traffic is tiny, correctness matters more.
  class DB
    SCHEMA = <<~SQL
      CREATE TABLE IF NOT EXISTS messages (
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        role       TEXT NOT NULL,             -- user / assistant
        kind       TEXT NOT NULL DEFAULT 'chat', -- chat / ack / error / research ("Researching: …") / document_link ("Document: …") / credential_request (a form in the app) / credential_note (set / revoked)
        speaker    TEXT,                      -- who sent it (user messages): "user:<id>" (passkey sign-in); a login name from the proxy in messages from before sign-in was required
        speaker_name TEXT,
        user_id    INTEGER,                   -- users.id of the sender (passkey sign-in, or linked by bin/mio-user)
        content    TEXT NOT NULL,
        reply_to   INTEGER,                   -- assistant messages: the user message answered
        document   TEXT,                      -- document_link: the document's file name
        credential TEXT,                      -- credential_request / credential_note: the credential's name
        actions    TEXT,                      -- assistant chat: JSON [{id, name, arguments, result}], what its job changed
        created_at TEXT NOT NULL
      );
      -- One run of one Mindset: an input, the tools it may use, and what its
      -- answer (the model's last turn) is for, all decided when it is made.
      CREATE TABLE IF NOT EXISTS jobs (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        message_id  INTEGER NOT NULL,         -- the family message it answers (its input); 0 when none
        mindset     TEXT NOT NULL DEFAULT 'assistant', -- the Mindset it went to (Router): inside (Mindsets::INSIDE) or outside (research, a family Mindset)
        input       TEXT,                     -- what it takes in when it answers no family message (Prompts); NULL for outside jobs (their task's card)
        tainted     INTEGER NOT NULL DEFAULT 0, -- 1: its input is untrusted (a document from outside): it starts tainted
        answer_as   TEXT NOT NULL DEFAULT 'reply', -- what its answer is for: reply (said in the chat) / verdict (on its task's document) / document (its task's result, outside)
        tell        TEXT NOT NULL DEFAULT 'tell', -- a reply: tell (always) / tell_if (only when there is something to tell)
        reply_to    INTEGER,                  -- a reply: the family message it answers in the chat
        status      TEXT NOT NULL,            -- queued / running / done / failed
        state       TEXT,                     -- JSON checkpoint of the agent loop; cleared when the job ends
        payload     TEXT,                     -- JSON {task_id} of the task it is for; a task's time: also due_at, late_minutes
        session     INTEGER,                  -- the session it runs in (sessions.id); set when it starts; NULL in older jobs
        error       TEXT,
        created_at  TEXT NOT NULL,
        started_at  TEXT,
        finished_at TEXT
      );
      CREATE INDEX IF NOT EXISTS jobs_status ON jobs(status, id);
      -- One call to a model (see Inferences).
      CREATE TABLE IF NOT EXISTS inferences (
        id                INTEGER PRIMARY KEY AUTOINCREMENT,
        job_id            INTEGER,
        stage             TEXT,
        llm               TEXT NOT NULL,      -- the endpoint's name in llms
        started_at        TEXT NOT NULL,
        duration_ms       INTEGER,
        input_tokens      INTEGER,
        output_tokens     INTEGER,
        generation_ms     INTEGER,            -- time spent producing the output
        tokens_per_second REAL,               -- output_tokens / generation time
        model             TEXT,               -- the endpoint's model at the time; NULL in older rows
        cached_tokens     INTEGER,            -- input tokens read from the provider's cache
        cost_usd          REAL                -- what the call cost; NULL: not known (no prices, older rows)
      );
      CREATE INDEX IF NOT EXISTS inferences_job ON inferences(job_id);
      -- One LLM session: one continuous history sent to a model (see
      -- Sessions). Jobs run in one, log lines belong to one.
      CREATE TABLE IF NOT EXISTS sessions (
        id               INTEGER PRIMARY KEY AUTOINCREMENT,
        kind             TEXT NOT NULL,       -- the Mindset its jobs run (chat / assistant / report / research ...)
        started_at       TEXT NOT NULL,
        start_message_id INTEGER,             -- chat: the first message of its history
        parent_id        INTEGER,             -- research / report: the session the task was asked in
        joined_into      INTEGER              -- chat: the session it was joined into (its jobs and logs moved there)
      );
      -- What the server logged (Logs::Recorder), with the job and session
      -- it was logged in (NULL: outside any job). Deleted after logs.keep_days.
      CREATE TABLE IF NOT EXISTS logs (
        id      INTEGER PRIMARY KEY AUTOINCREMENT,
        at      TEXT NOT NULL,
        level   TEXT NOT NULL,                -- debug / info / warn / error / fatal
        job_id  INTEGER,
        session INTEGER,
        text    TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS logs_session ON logs(session, id);
      CREATE INDEX IF NOT EXISTS logs_at ON logs(at);
      -- Full-text index over chat messages (not acks/errors). trigram works
      -- for Japanese, which has no spaces; terms shorter than 3 characters
      -- fall back to LIKE (see search_messages).
      CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
        content, content='messages', content_rowid='id', tokenize='trigram'
      );
      CREATE TRIGGER IF NOT EXISTS messages_fts_insert AFTER INSERT ON messages WHEN new.kind = 'chat' BEGIN
        INSERT INTO messages_fts (rowid, content) VALUES (new.id, new.content);
      END;
      -- Work the family asked for (see Tasks). scope: external (its content
      -- goes out; cleansed first) / internal (stays in the house).
      -- proposed is what the model wrote; content is what the task works
      -- on (external: after cleansing), NULL until then and when blocked.
      -- A task with a time waits for due_at as scheduled; the Router hands
      -- it out then (Router#dispatch).
      CREATE TABLE IF NOT EXISTS tasks (
        id             INTEGER PRIMARY KEY AUTOINCREMENT,
        scope          TEXT NOT NULL,
        kind           TEXT NOT NULL,         -- research / todo
        proposed       TEXT NOT NULL,         -- JSON
        content        TEXT,                  -- JSON; todo: {text}
        requested_by   TEXT,
        origin         TEXT NOT NULL,         -- the Mindset of the job that asked for it: chat / heartbeat / assistant
        origin_job_id  INTEGER,
        reply_to       INTEGER,               -- chat: the family message that asked
        url_sources    TEXT,                  -- JSON {url => message id it was pasted in}; stays inside
        status         TEXT NOT NULL,         -- scheduled / proposed / cleansed / queued / running / done / failed / blocked / cancelled
        due_at         TEXT,                  -- scheduled: the next time to run (ISO8601); NULL: at once
        repeat         TEXT,                  -- daily / weekdays / weekly (Tasks::REPEATS); NULL: once
        tell           TEXT,                  -- tell (always tell the family) / tell_if (only when there is something to tell)
        blocked_reason TEXT,
        document       TEXT,                  -- the result's file name (see Documents)
        mindset        TEXT,                  -- the Mindset it ran with, chosen when it starts (Router)
        result         TEXT,                  -- old research cards only; now the result is a document
        error          TEXT,
        created_at     TEXT NOT NULL,
        finished_at    TEXT
      );
      -- The family members who sign in with passkeys (see Auth). name is
      -- what the chat and the model call them; webauthn_id is the user
      -- handle stored in their passkeys (base64url, random).
      CREATE TABLE IF NOT EXISTS users (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        name        TEXT NOT NULL UNIQUE,
        webauthn_id TEXT NOT NULL UNIQUE,
        created_at  TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS passkeys (
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        user_id       INTEGER NOT NULL,
        credential_id TEXT NOT NULL UNIQUE,   -- base64url
        public_key    TEXT NOT NULL,          -- COSE key, base64url
        sign_count    INTEGER NOT NULL DEFAULT 0,
        created_at    TEXT NOT NULL,
        last_used_at  TEXT
      );
      -- Bearer tokens of the app. Only the SHA-256 of a token is kept.
      CREATE TABLE IF NOT EXISTS auth_tokens (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        user_id      INTEGER NOT NULL,
        token_hash   TEXT NOT NULL UNIQUE,
        device       TEXT,                    -- the name the family gave the device when signing in
        created_at   TEXT NOT NULL,
        last_used_at TEXT NOT NULL
      );
      -- One-use invitations to register a passkey. Only the SHA-256 of the code is kept.
      CREATE TABLE IF NOT EXISTS invites (
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        code_hash  TEXT NOT NULL UNIQUE,
        created_by INTEGER,                   -- users.id; NULL: made with bin/mio-user
        for_user   INTEGER,                   -- users.id: adds a passkey to this user (bin/mio-user invite ID); NULL: a new user
        created_at TEXT NOT NULL,
        expires_at TEXT NOT NULL,
        used_by    INTEGER,                   -- users.id of who registered with it
        used_at    TEXT
      );
      -- Secrets toolsets use (see Credentials). spec: JSON of how it is used
      -- and where it may go, fixed by the slot; secret: the value, encrypted
      -- and bound to name and spec. Nothing returns secret.
      CREATE TABLE IF NOT EXISTS credentials (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        name         TEXT NOT NULL UNIQUE,
        spec         TEXT NOT NULL,
        purpose      TEXT,
        status       TEXT NOT NULL,           -- requested / set / revoked
        secret       TEXT,
        requested_by TEXT,
        requested_at TEXT NOT NULL,
        set_by       TEXT,
        set_at       TEXT,
        expires_at   TEXT,
        revoked_at   TEXT,
        last_used_at TEXT
      );
      -- Every use of a credential: by which toolset's tool, to where, in which job.
      CREATE TABLE IF NOT EXISTS credential_uses (
        id       INTEGER PRIMARY KEY AUTOINCREMENT,
        name     TEXT NOT NULL,
        toolset  TEXT NOT NULL,
        tool     TEXT NOT NULL,
        origin   TEXT NOT NULL,
        job_id   INTEGER,
        at       TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS meta (
        key   TEXT PRIMARY KEY,
        value TEXT
      );
    SQL

    # logger: told what was migrated.
    def initialize(path, logger: nil)
      FileUtils.mkdir_p(File.dirname(path)) unless path == ":memory:"
      @db = SQLite3::Database.new(path)
      @db.results_as_hash = true
      @db.busy_timeout = 5000
      @db.execute("PRAGMA journal_mode=WAL") unless path == ":memory:"
      fts_existed = @db.get_first_value("SELECT 1 FROM sqlite_master WHERE name = 'messages_fts'")
      @db.execute_batch(SCHEMA)
      # Databases created before the index existed: index what is already there.
      @db.execute("INSERT INTO messages_fts (rowid, content) SELECT id, content FROM messages WHERE kind = 'chat'") unless fts_existed
      # A job is a run of a Mindset with its input; it named a kind before
      # (kept as legacy_kind: Worker#adopt gives a waiting one its input).
      @db.execute("ALTER TABLE jobs RENAME COLUMN kind TO legacy_kind") if columns("jobs").include?("kind")
      add_column("jobs", "mindset", "TEXT NOT NULL DEFAULT 'assistant'")
      add_column("jobs", "input", "TEXT")
      add_column("jobs", "tainted", "INTEGER NOT NULL DEFAULT 0")
      add_column("jobs", "answer_as", "TEXT NOT NULL DEFAULT 'reply'")
      add_column("jobs", "tell", "TEXT NOT NULL DEFAULT 'tell'")
      add_column("jobs", "reply_to", "INTEGER")
      # ... and before reminder jobs.
      add_column("jobs", "payload", "TEXT")
      # ... and before replies kept what their job did.
      add_column("messages", "actions", "TEXT")
      migrate_documents_links
      # ... and before tasks kept where their URLs came from.
      add_column("tasks", "url_sources", "TEXT")
      # ... and before jobs ran in sessions (older jobs are in none).
      add_column("jobs", "session", "INTEGER")
      # ... and before inferences kept the model and the cost (older rows
      # stay NULL: their cost is not known).
      add_column("inferences", "model", "TEXT")
      add_column("inferences", "cached_tokens", "INTEGER")
      add_column("inferences", "cost_usd", "REAL")
      @db.execute("CREATE INDEX IF NOT EXISTS inferences_started ON inferences(started_at)")
      # ... and before users signed in with passkeys.
      add_column("messages", "user_id", "INTEGER")
      # ... and before signed-in devices had names.
      add_column("auth_tokens", "device", "TEXT")
      # ... and before chat could ask for credentials.
      add_column("messages", "credential", "TEXT")
      # ... and before tasks were routed to a Mindset.
      add_column("tasks", "mindset", "TEXT")
      migrate_research_cards(logger)
      # ... and before tasks had a time.
      add_column("tasks", "due_at", "TEXT")
      add_column("tasks", "repeat", "TEXT")
      add_column("tasks", "tell", "TEXT")
      migrate_reminders(logger)
      migrate_job_kinds if columns("jobs").include?("legacy_kind")
      # allowed_urls, if an old database has it, is no longer read: a task's
      # URLs are looked up in the messages it answers (url_source).
      @mutex = Mutex.new
    end

    def now = Time.now.iso8601(3)

    def sync(&) = @mutex.synchronize(&)

    # --- messages -----------------------------------------------------------

    # actions: what the job behind an assistant reply changed (Agent#actions).
    def add_message(role:, content:, kind: "chat", speaker: nil, speaker_name: nil, user_id: nil, reply_to: nil, document: nil,
                    actions: nil, credential: nil)
      actions = actions && !actions.empty? ? JSON.generate(actions) : nil
      sync do
        @db.execute(<<~SQL, [role, kind, speaker, speaker_name, user_id, content, reply_to, document, actions, credential, now])
          INSERT INTO messages (role, kind, speaker, speaker_name, user_id, content, reply_to, document, actions, credential, created_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        SQL
        row(@db.execute("SELECT * FROM messages WHERE id = ?", [@db.last_insert_row_id]).first)
      end
    end

    def message(id) = sync { row(@db.execute("SELECT * FROM messages WHERE id = ?", [id]).first) }

    def messages(after: nil, limit: 100)
      sync do
        rows = if after
          @db.execute("SELECT * FROM messages WHERE id > ? ORDER BY id LIMIT ?", [after, limit])
        else
          @db.execute("SELECT * FROM (SELECT * FROM messages ORDER BY id DESC LIMIT ?) ORDER BY id", [limit])
        end
        rows.map { row(_1) }
      end
    end

    # Conversation turns for the LLM: each user chat message with id in
    # [from, before), followed by the reply to it, as [[user, reply...], ...].
    # Acks and errors are UI-only. Grouping by thread keeps roles alternating
    # even when several messages were sent before the first reply arrived.
    # Assistant chat messages that answer nothing (a heartbeat or reminder
    # speaking up) are turns of their own, [[assistant]], in id order.
    # With limit, only the last `limit` user turns (and the unanswering
    # messages after the first of them).
    def history_turns(before:, from: 0, limit: nil)
      sync do
        users = if limit
          @db.execute(<<~SQL, [from, before, limit]).reverse
            SELECT * FROM messages
            WHERE role = 'user' AND kind = 'chat' AND id >= ? AND id < ?
            ORDER BY id DESC LIMIT ?
          SQL
        else
          @db.execute(<<~SQL, [from, before])
            SELECT * FROM messages
            WHERE role = 'user' AND kind = 'chat' AND id >= ? AND id < ?
            ORDER BY id
          SQL
        end
        lower = limit && users.any? ? users.first["id"] : from
        spoken = @db.execute(<<~SQL, [lower, before]).map { [row(_1)] }
          SELECT * FROM messages
          WHERE role = 'assistant' AND kind = 'chat' AND reply_to IS NULL AND id >= ? AND id < ?
          ORDER BY id
        SQL
        next spoken if users.empty?
        ids = users.map { _1["id"] }
        replies = @db.execute(<<~SQL, ids).group_by { _1["reply_to"] }
          SELECT * FROM messages
          WHERE role = 'assistant' AND kind = 'chat' AND reply_to IN (#{(["?"] * ids.size).join(",")})
          ORDER BY id
        SQL
        turns = users.map { |u| [row(u), *Array(replies[u["id"]]).map { row(_1) }] }
        (turns + spoken).sort_by { _1.first["id"] }
      end
    end

    # An id greater than every message's, for a prompt that is not stored.
    def next_message_id = sync { @db.get_first_value("SELECT COALESCE(MAX(id), 0) + 1 FROM messages") }

    def last_user_message_at
      sync { @db.get_first_value("SELECT created_at FROM messages WHERE role = 'user' AND kind = 'chat' ORDER BY id DESC LIMIT 1") }
    end

    # Number of turns (user chat messages) before the given id, and when the
    # oldest of them was sent.
    def turns_summary(before:)
      sync do
        r = @db.execute("SELECT COUNT(*) AS n, MIN(created_at) AS oldest FROM messages WHERE role = 'user' AND kind = 'chat' AND id < ?", [before]).first
        { count: r["n"], oldest_at: r["oldest"] }
      end
    end

    # Chat messages (both sides) matching any of the terms, belonging to turns
    # before `before`. Messages matching more terms come first, then newer ones.
    def search_messages(terms, before:, limit:)
      return [] if terms.empty?
      conds = []
      params = []
      terms.each do |t|
        if t.length >= 3
          conds << "(m.id IN (SELECT rowid FROM messages_fts WHERE messages_fts MATCH ?))"
          params << %("#{t.gsub('"', '""')}")
        else
          conds << "(m.content LIKE ? ESCAPE '\\')"
          params << "%#{t.gsub(/[\\%_]/) { "\\#{_1}" }}%"
        end
      end
      sync do
        @db.execute(<<~SQL, [*params, before, limit]).map { row(_1).except("score") }
          SELECT * FROM (
            SELECT m.*, (#{conds.join(" + ")}) AS score FROM messages m
            WHERE m.kind = 'chat' AND COALESCE(m.reply_to, m.id) < ?
          ) WHERE score > 0
          ORDER BY score DESC, id DESC LIMIT ?
        SQL
      end
    end

    # --- meta ---------------------------------------------------------------

    def meta(key) = sync { @db.get_first_value("SELECT value FROM meta WHERE key = ?", [key]) }

    def set_meta(key, value)
      sync { @db.execute("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [key, value.to_s]) }
    end

    # --- jobs ---------------------------------------------------------------

    # mindset: the name of the Mindset it goes to. spec: its input and the
    # rest (insert_job).
    def enqueue(message_id, mindset: Mindsets::ASSISTANT.name, payload: nil, **spec)
      sync { insert_job(message_id, mindset, payload, spec) }
    end

    # Oldest queued job, marked running atomically. outside: false takes only
    # the inside's jobs (Mindsets::INSIDE), true only the outside's, nil any.
    def claim_job(outside: nil)
      sync do
        job = @db.execute("SELECT * FROM jobs WHERE status = 'queued' #{side_filter(outside)} ORDER BY id LIMIT 1").first
        next nil unless job
        @db.execute("UPDATE jobs SET status = 'running', started_at = ? WHERE id = ?", [now, job["id"]])
        job_row(job.merge("status" => "running"))
      end
    end

    # Gives a job its input and the rest (insert_job's spec), when it was
    # queued without them (Worker#adopt).
    def set_job_spec(id, input:, tainted: false, answer_as: "reply", tell: "tell", reply_to: nil)
      sync do
        @db.execute("UPDATE jobs SET input = ?, tainted = ?, answer_as = ?, tell = ?, reply_to = ? WHERE id = ?",
                    [input, tainted ? 1 : 0, answer_as, tell, reply_to, id])
      end
    end

    # An outside job's Mindset, once the Router has chosen it.
    def set_job_mindset(id, name) = sync { @db.execute("UPDATE jobs SET mindset = ? WHERE id = ?", [name, id]) }

    def save_job_state(id, state)
      sync { @db.execute("UPDATE jobs SET state = ? WHERE id = ?", [JSON.generate(state), id]) }
    end

    # The checkpoint is only for resuming: an ended job does not keep it.
    def finish_job(id, status:, error: nil)
      sync { @db.execute("UPDATE jobs SET status = ?, error = ?, finished_at = ?, state = NULL WHERE id = ?", [status, error, now, id]) }
    end

    def job(id) = sync { (r = @db.execute("SELECT * FROM jobs WHERE id = ?", [id]).first) && job_row(r) }

    # The latest jobs, newest first, each with what its inferences add up to.
    def recent_jobs(limit: 10)
      sync do
        @db.execute(<<~SQL, [limit]).map { row(_1).except("state") }
          SELECT j.*, COALESCE(x.n, 0) AS inferences, x.input_tokens, x.output_tokens, x.generation_ms
          FROM jobs j LEFT JOIN (
            SELECT job_id, COUNT(*) AS n, SUM(input_tokens) AS input_tokens, SUM(output_tokens) AS output_tokens,
                   SUM(generation_ms) AS generation_ms
            FROM inferences GROUP BY job_id
          ) x ON x.job_id = j.id
          ORDER BY j.id DESC LIMIT ?
        SQL
      end
    end

    # --- inferences ---------------------------------------------------------

    def add_inference(llm:, started_at:, job_id: nil, stage: nil, duration_ms: nil, input_tokens: nil, output_tokens: nil,
                      generation_ms: nil, tokens_per_second: nil, model: nil, cached_tokens: nil, cost_usd: nil)
      values = [job_id, stage, llm, started_at, duration_ms, input_tokens, output_tokens, generation_ms, tokens_per_second,
                model, cached_tokens, cost_usd]
      sync do
        @db.execute(<<~SQL, values)
          INSERT INTO inferences (job_id, stage, llm, started_at, duration_ms, input_tokens, output_tokens, generation_ms,
                                  tokens_per_second, model, cached_tokens, cost_usd)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        SQL
      end
    end

    # What the inferences since `since` (an ISO8601 time; nil: all) add up
    # to, per endpoint (llm) and model, costliest first. cost_usd is nil when
    # none of the calls has a cost; priced_calls counts those that do.
    def usage_by_model(since: nil)
      where = since ? "WHERE started_at >= ?" : ""
      sync do
        @db.execute(<<~SQL, since ? [since] : []).map { row(_1) }
          SELECT llm, model, COUNT(*) AS calls, COALESCE(SUM(input_tokens), 0) AS input_tokens,
                 COALESCE(SUM(cached_tokens), 0) AS cached_tokens, COALESCE(SUM(output_tokens), 0) AS output_tokens,
                 SUM(cost_usd) AS cost_usd, COUNT(cost_usd) AS priced_calls
          FROM inferences #{where}
          GROUP BY llm, model
          ORDER BY COALESCE(SUM(cost_usd), -1) DESC, calls DESC, llm, model
        SQL
      end
    end

    def inferences(job_id: nil)
      sync do
        rows = job_id ? @db.execute("SELECT * FROM inferences WHERE job_id = ? ORDER BY id", [job_id]) : @db.execute("SELECT * FROM inferences ORDER BY id")
        rows.map { row(_1) }
      end
    end

    # Jobs interrupted by a crash go back to the queue, keeping their checkpoint.
    def requeue_running
      sync { @db.execute("UPDATE jobs SET status = 'queued' WHERE status = 'running'") }
    end

    # The inside's queue.
    def queued_count = sync { @db.get_first_value("SELECT COUNT(*) FROM jobs WHERE status = 'queued' #{side_filter(false)}") }

    # The outside's jobs (research) waiting or running.
    def research_count
      sync { @db.get_first_value("SELECT COUNT(*) FROM jobs WHERE status IN ('queued', 'running') #{side_filter(true)}") }
    end

    # Any of the inside's jobs waiting or running. The outside runs on its
    # own and does not count.
    def busy?
      sync { !@db.execute("SELECT 1 FROM jobs WHERE status IN ('queued', 'running') #{side_filter(false)} LIMIT 1").empty? }
    end

    # --- logs ---------------------------------------------------------------

    def add_log(level:, text:, job_id: nil, session: nil)
      sync do
        @db.execute("INSERT INTO logs (at, level, job_id, session, text) VALUES (?, ?, ?, ?, ?)",
                    [now, level, job_id, session, text])
        row(@db.execute("SELECT * FROM logs WHERE id = ?", [@db.last_insert_row_id]).first)
      end
    end

    # Newest first. session: that session's lines only. before / after:
    # lines with a smaller / greater id (paging back, catching up).
    def logs(session: nil, before: nil, after: nil, limit: 200)
      conds = []
      params = []
      if session
        conds << "session = ?"
        params << session
      end
      if before
        conds << "id < ?"
        params << before
      end
      if after
        conds << "id > ?"
        params << after
      end
      where = conds.empty? ? "" : "WHERE #{conds.join(" AND ")}"
      sync { @db.execute("SELECT * FROM logs #{where} ORDER BY id DESC LIMIT ?", [*params, limit]).map { row(_1) } }
    end

    # Deletes the lines logged before `before` (an ISO8601 time).
    def prune_logs(before:) = sync { @db.execute("DELETE FROM logs WHERE at < ?", [before]) }

    # --- sessions (see Sessions) ------------------------------------------

    def add_session(kind:, start_message_id: nil, parent_id: nil)
      sync do
        @db.execute("INSERT INTO sessions (kind, started_at, start_message_id, parent_id) VALUES (?, ?, ?, ?)",
                    [kind, now, start_message_id, parent_id])
        row(@db.execute("SELECT * FROM sessions WHERE id = ?", [@db.last_insert_row_id]).first)
      end
    end

    def session(id) = sync { row(@db.execute("SELECT * FROM sessions WHERE id = ?", [id]).first) }

    def set_job_session(job_id, session_id)
      sync { @db.execute("UPDATE jobs SET session = ? WHERE id = ?", [session_id, job_id]) }
    end

    # The newest chat session not joined into another.
    def latest_chat_session
      sync { row(@db.execute("SELECT * FROM sessions WHERE kind = 'chat' AND joined_into IS NULL ORDER BY id DESC LIMIT 1").first) }
    end

    # The chat session just before this one (not joined into another).
    def previous_chat_session(id)
      sync do
        row(@db.execute("SELECT * FROM sessions WHERE kind = 'chat' AND joined_into IS NULL AND id < ? ORDER BY id DESC LIMIT 1", [id]).first)
      end
    end

    # Whether another session was joined into this one.
    def session_absorbed?(id) = sync { !@db.execute("SELECT 1 FROM sessions WHERE joined_into = ? LIMIT 1", [id]).empty? }

    # Joins session `id` into `into`: its jobs, log lines and children move
    # there, in one transaction.
    def join_session(id, into:)
      sync do
        @db.transaction do
          @db.execute("UPDATE sessions SET joined_into = ? WHERE id = ?", [into, id])
          @db.execute("UPDATE sessions SET parent_id = ? WHERE parent_id = ?", [into, id])
          @db.execute("UPDATE jobs SET session = ? WHERE session = ?", [into, id])
          @db.execute("UPDATE logs SET session = ? WHERE session = ?", [into, id])
        end
      end
    end

    # The latest chat message (either side) before this id.
    def last_chat_message_before(id)
      sync { row(@db.execute("SELECT * FROM messages WHERE kind = 'chat' AND id < ? ORDER BY id DESC LIMIT 1", [id]).first) }
    end

    # Each session with the first of its jobs (first_job: the job row) and
    # when its last job ended (ended_at), newest first.
    def sessions_with_jobs(ids)
      ids = ids.compact.uniq
      return [] if ids.empty?
      sync do
        @db.execute(<<~SQL, ids).map do |r|
          SELECT s.*, MIN(j.id) AS first_job_id, MAX(COALESCE(j.finished_at, j.started_at, j.created_at)) AS ended_at
          FROM sessions s LEFT JOIN jobs j ON j.session = s.id
          WHERE s.id IN (#{(["?"] * ids.size).join(",")}) GROUP BY s.id ORDER BY s.id DESC
        SQL
          first = r["first_job_id"] && @db.execute("SELECT * FROM jobs WHERE id = ?", [r["first_job_id"]]).first
          row(r).except("first_job_id").merge("first_job" => first && job_row(first).except("state"))
        end
      end
    end

    # The session of the job that created the task (nil: none).
    def task_origin_session(task_id)
      sync do
        @db.get_first_value("SELECT j.session FROM tasks t JOIN jobs j ON j.id = t.origin_job_id WHERE t.id = ?", [task_id])
      end
    end

    # --- tasks --------------------------------------------------------------
    # A task moves on through Tasks; see there.

    # url_sources: {url => message id}, where each URL of the task was pasted.
    # A scheduled task (status: "scheduled") has its content from the start
    # and waits for due_at.
    def add_task(scope:, kind:, proposed:, origin:, requested_by: nil, origin_job_id: nil, reply_to: nil, url_sources: nil,
                 content: nil, status: "proposed", due_at: nil, repeat: nil, tell: nil)
      sources = url_sources && !url_sources.empty? ? JSON.generate(url_sources) : nil
      values = [scope, kind, JSON.generate(proposed), content && JSON.generate(content), requested_by, origin, origin_job_id, reply_to,
                sources, status, due_at, repeat, tell, now]
      sync do
        @db.execute(<<~SQL, values)
          INSERT INTO tasks (scope, kind, proposed, content, requested_by, origin, origin_job_id, reply_to, url_sources, status,
                             due_at, repeat, tell, created_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        SQL
        task_row(@db.execute("SELECT * FROM tasks WHERE id = ?", [@db.last_insert_row_id]).first)
      end
    end

    def task(id) = sync { task_row(@db.execute("SELECT * FROM tasks WHERE id = ?", [id]).first) }

    # Tasks waiting for their time, by id (kind: only that kind).
    def scheduled_tasks(kind: nil)
      sql = "SELECT * FROM tasks WHERE status = 'scheduled' #{"AND kind = ?" if kind} ORDER BY id"
      sync { @db.execute(sql, kind ? [kind] : []).map { task_row(_1) } }
    end

    # scheduled -> cancelled; false when it is no longer waiting.
    def cancel_task(id)
      sync do
        @db.execute("UPDATE tasks SET status = 'cancelled', finished_at = ? WHERE id = ? AND status = 'scheduled'", [now, id])
        @db.changes == 1
      end
    end

    # Hands out a scheduled task whose time has come, in one transaction,
    # so it never runs twice: queues its job (unless payload is nil: a
    # skipped time) and either moves it on to next_due_at (repeating; it
    # stays scheduled) or makes it queued (once). Returns the job's id, or
    # nil when nothing was queued (skipped, or no longer scheduled).
    # mindset: the one the Router chose; the job runs it, the task records
    # it. spec: the job's input and the rest (insert_job).
    def dispatch_task(id, payload:, mindset:, next_due_at: nil, **spec)
      sync do
        job_id = nil
        @db.transaction do
          if next_due_at
            @db.execute("UPDATE tasks SET due_at = ?, mindset = COALESCE(?, mindset) WHERE id = ? AND status = 'scheduled'",
                        [next_due_at, mindset, id])
          else
            @db.execute("UPDATE tasks SET status = 'queued', mindset = ? WHERE id = ? AND status = 'scheduled'", [mindset, id])
          end
          job_id = insert_job(0, mindset, payload.merge("task_id" => id), spec) if payload && @db.changes == 1
        end
        job_id
      end
    end

    # A one-off scheduled task's run: queued -> running, then -> done /
    # failed. A repeating one stays scheduled, so neither touches it.
    def start_scheduled_run(id) = sync { @db.execute("UPDATE tasks SET status = 'running' WHERE id = ? AND status = 'queued'", [id]) }

    def end_scheduled_run(id, status:, error: nil)
      sync do
        @db.execute("UPDATE tasks SET status = ?, error = ?, finished_at = ? WHERE id = ? AND status IN ('queued', 'running')",
                    [status, error, now, id])
      end
    end

    # proposed -> cleansed, with what the task will work on.
    def cleanse_task(id, content)
      sync { @db.execute("UPDATE tasks SET status = 'cleansed', content = ? WHERE id = ? AND status = 'proposed'", [JSON.generate(content), id]) }
    end

    # proposed -> blocked: nothing of it goes anywhere.
    def block_task(id, reason)
      sync { @db.execute("UPDATE tasks SET status = 'blocked', blocked_reason = ?, finished_at = ? WHERE id = ? AND status = 'proposed'", [reason, now, id]) }
    end

    # cleansed -> queued, with its job (running `mindset`) in the same transaction.
    def queue_task(id, mindset:)
      sync do
        @db.transaction do
          @db.execute("UPDATE tasks SET status = 'queued' WHERE id = ? AND status = 'cleansed'", [id])
          raise ArgumentError, "task #{id} is not cleansed" unless @db.changes == 1
          insert_job(0, mindset, { "task_id" => id }, answer_as: "document")
        end
      end
    end

    def start_task(id) = sync { @db.execute("UPDATE tasks SET status = 'running' WHERE id = ?", [id]) }

    def set_task_mindset(id, name) = sync { @db.execute("UPDATE tasks SET mindset = ? WHERE id = ?", [name, id]) }

    def tasks_for_job(job_id) = sync { @db.get_first_value("SELECT COUNT(*) FROM tasks WHERE origin_job_id = ?", [job_id]) }

    # Ends the task's job and the task (done / failed) and queues the
    # inside's job that comes next (next_job: its mindset, input and spec;
    # see insert_job), in one transaction, so it comes exactly once.
    def finish_task(job_id, task_id, status:, next_job:, document: nil, error: nil)
      sync do
        @db.transaction do
          t = now
          @db.execute("UPDATE tasks SET status = ?, document = ?, error = ?, finished_at = ? WHERE id = ?",
                      [status, document, error, t, task_id])
          @db.execute("UPDATE jobs SET status = ?, error = ?, finished_at = ?, state = NULL WHERE id = ?",
                      [status == "done" ? "done" : "failed", error, t, job_id])
          spec = next_job.dup
          insert_job(0, spec.delete(:mindset), { "task_id" => task_id }, spec)
        end
      end
    end

    ACTIVE_TASK = %w[proposed cleansed queued running].freeze
    # Scheduled tasks are neither: they wait (status lists them apart).
    ENDED_TASK = %w[done failed blocked cancelled].freeze

    # Tasks not ended yet, oldest first.
    def active_tasks(limit: 10)
      sync { @db.execute("SELECT * FROM tasks WHERE status IN (#{quoted(ACTIVE_TASK)}) ORDER BY id LIMIT ?", [limit]).map { task_row(_1) } }
    end

    # Tasks that ended since `since`, newest first.
    def ended_tasks(since:, limit: 5)
      sync do
        @db.execute(<<~SQL, [since, limit]).map { task_row(_1) }
          SELECT * FROM tasks WHERE status IN (#{quoted(ENDED_TASK)}) AND COALESCE(finished_at, created_at) >= ?
          ORDER BY id DESC LIMIT ?
        SQL
      end
    end

    # Every task, newest first (for the app's task list).
    def tasks(limit: 100)
      sync { @db.execute("SELECT * FROM tasks ORDER BY id DESC LIMIT ?", [limit]).map { task_row(_1) } }
    end

    # A job's task: payloads from before tasks name it card_id.
    def self.task_id(payload) = payload.is_a?(Hash) ? payload["task_id"] || payload["card_id"] : nil

    # --- credentials (see Credentials) ------------------------------------

    def credential(name) = sync { row(@db.execute("SELECT * FROM credentials WHERE name = ?", [name]).first) }

    def credentials = sync { @db.execute("SELECT * FROM credentials ORDER BY id").map { row(_1) } }

    # A slot waiting for a value; asking again starts it over (no value).
    def request_credential(name:, spec:, purpose:, requested_by: nil)
      sync do
        @db.execute(<<~SQL, [name, JSON.generate(spec), purpose, requested_by, now])
          INSERT INTO credentials (name, spec, purpose, status, requested_by, requested_at) VALUES (?, ?, ?, 'requested', ?, ?)
          ON CONFLICT(name) DO UPDATE SET spec = excluded.spec, purpose = excluded.purpose, status = 'requested',
            requested_by = excluded.requested_by, requested_at = excluded.requested_at, secret = NULL, set_by = NULL,
            set_at = NULL, expires_at = NULL, revoked_at = NULL
        SQL
        row(@db.execute("SELECT * FROM credentials WHERE name = ?", [name]).first)
      end
    end

    def set_credential(name, secret:, set_by:, expires_at: nil)
      sync do
        @db.execute("UPDATE credentials SET status = 'set', secret = ?, set_by = ?, set_at = ?, expires_at = ? WHERE name = ?",
                    [secret, set_by, now, expires_at, name])
      end
    end

    # Erases the value; false when there is nothing to revoke.
    def revoke_credential(name)
      sync do
        @db.execute("UPDATE credentials SET status = 'revoked', secret = NULL, revoked_at = ? WHERE name = ? AND status != 'revoked'",
                    [now, name])
        @db.changes == 1
      end
    end

    def add_credential_use(name:, toolset:, tool:, origin:, job_id: nil)
      sync do
        t = now
        @db.execute("INSERT INTO credential_uses (name, toolset, tool, origin, job_id, at) VALUES (?, ?, ?, ?, ?, ?)",
                    [name, toolset, tool, origin, job_id, t])
        @db.execute("UPDATE credentials SET last_used_at = ? WHERE name = ?", [t, name])
      end
    end

    def credential_uses(name) = sync { @db.execute("SELECT * FROM credential_uses WHERE name = ? ORDER BY id", [name]).map { row(_1) } }

    # Who has spoken here, and the users: their names never leave the
    # house. ("user:<id>" speakers are not names.)
    def speaker_names
      sync do
        spoken = @db.execute("SELECT DISTINCT speaker, speaker_name FROM messages WHERE role = 'user'")
                    .flat_map { [_1["speaker"], _1["speaker_name"]] }
        users = @db.execute("SELECT name FROM users").map { _1["name"] }
        (spoken + users).compact.reject { _1.match?(/\Auser:\d+\z/) }.uniq
      end
    end

    # --- users and sign-in (see Auth) -----------------------------------

    def user(id) = sync { row(@db.execute("SELECT * FROM users WHERE id = ?", [id]).first) }

    def user_named(name) = sync { row(@db.execute("SELECT * FROM users WHERE name = ?", [name]).first) }

    def users = sync { @db.execute("SELECT * FROM users ORDER BY id").map { row(_1) } }

    def add_invite(code_hash:, expires_at:, created_by: nil, for_user: nil)
      sync do
        @db.execute("INSERT INTO invites (code_hash, created_by, for_user, created_at, expires_at) VALUES (?, ?, ?, ?, ?)",
                    [code_hash, created_by, for_user, now, expires_at])
      end
    end

    # Uses the invite and adds a passkey to an existing user, in one
    # transaction. false when the invite was used meanwhile.
    def add_passkey(invite_id:, user_id:, credential_id:, public_key:, sign_count:)
      sync do
        @db.transaction do
          t = now
          @db.execute("UPDATE invites SET used_at = ?, used_by = ? WHERE id = ? AND used_at IS NULL", [t, user_id, invite_id])
          raise SQLite3::ConstraintException, "invite used" unless @db.changes == 1
          @db.execute("INSERT INTO passkeys (user_id, credential_id, public_key, sign_count, created_at) VALUES (?, ?, ?, ?, ?)",
                      [user_id, credential_id, public_key, sign_count, t])
        end
        true
      rescue SQLite3::ConstraintException
        false
      end
    end

    # An invite that can still be used (unused, not expired at `at`).
    def usable_invite(code_hash, at:)
      sync do
        row(@db.execute("SELECT * FROM invites WHERE code_hash = ? AND used_at IS NULL AND expires_at > ?", [code_hash, at]).first)
      end
    end

    # Uses the invite and adds the user with their first passkey, in one
    # transaction: an invite makes one user only. nil when the invite was
    # used meanwhile or the name was taken.
    def register_user(invite_id:, name:, webauthn_id:, credential_id:, public_key:, sign_count:)
      sync do
        user_id = nil
        @db.transaction do
          t = now
          @db.execute("UPDATE invites SET used_at = ? WHERE id = ? AND used_at IS NULL", [t, invite_id])
          raise SQLite3::ConstraintException, "invite used" unless @db.changes == 1
          @db.execute("INSERT INTO users (name, webauthn_id, created_at) VALUES (?, ?, ?)", [name, webauthn_id, t])
          user_id = @db.last_insert_row_id
          @db.execute("UPDATE invites SET used_by = ? WHERE id = ?", [user_id, invite_id])
          @db.execute("INSERT INTO passkeys (user_id, credential_id, public_key, sign_count, created_at) VALUES (?, ?, ?, ?, ?)",
                      [user_id, credential_id, public_key, sign_count, t])
        end
        row(@db.execute("SELECT * FROM users WHERE id = ?", [user_id]).first)
      rescue SQLite3::ConstraintException
        nil
      end
    end

    def passkeys_of(user_id) = sync { @db.execute("SELECT * FROM passkeys WHERE user_id = ? ORDER BY id", [user_id]).map { row(_1) } }

    def passkey(credential_id) = sync { row(@db.execute("SELECT * FROM passkeys WHERE credential_id = ?", [credential_id]).first) }

    def touch_passkey(id, sign_count:)
      sync { @db.execute("UPDATE passkeys SET sign_count = ?, last_used_at = ? WHERE id = ?", [sign_count, now, id]) }
    end

    def add_auth_token(user_id:, token_hash:, device: nil)
      sync do
        t = now
        @db.execute("INSERT INTO auth_tokens (user_id, token_hash, device, created_at, last_used_at) VALUES (?, ?, ?, ?, ?)",
                    [user_id, token_hash, device, t, t])
      end
    end

    # The user's signed-in devices (tokens used since `since`), most recently used first.
    def auth_tokens_of(user_id, since:)
      sync do
        @db.execute("SELECT * FROM auth_tokens WHERE user_id = ? AND last_used_at > ? ORDER BY last_used_at DESC, id DESC",
                    [user_id, since]).map { row(_1) }
      end
    end

    # Signs one of the user's devices out; false if it is not theirs (or gone).
    def delete_auth_token_of(user_id, id)
      sync do
        @db.execute("DELETE FROM auth_tokens WHERE id = ? AND user_id = ?", [id, user_id])
        @db.changes == 1
      end
    end

    # The token's row with its user's name (user_name), if it was used since `since`.
    def auth_token(token_hash, since:)
      sync do
        row(@db.execute(<<~SQL, [token_hash, since]).first)
          SELECT t.*, u.name AS user_name FROM auth_tokens t JOIN users u ON u.id = t.user_id
          WHERE t.token_hash = ? AND t.last_used_at > ?
        SQL
      end
    end

    def touch_auth_token(id) = sync { @db.execute("UPDATE auth_tokens SET last_used_at = ? WHERE id = ?", [now, id]) }

    def delete_auth_token(token_hash) = sync { @db.execute("DELETE FROM auth_tokens WHERE token_hash = ?", [token_hash]) }

    # Signs the user out everywhere (bin/mio-user revoke).
    def delete_auth_tokens(user_id) = sync { @db.execute("DELETE FROM auth_tokens WHERE user_id = ?", [user_id]) }

    # Old messages sent under a proxy login name become this user's (bin/mio-user link).
    def link_speaker(login, user_id)
      sync do
        @db.execute("UPDATE messages SET user_id = ? WHERE role = 'user' AND speaker = ? AND user_id IS NULL", [user_id, login])
        @db.changes
      end
    end

    # The id of the family chat message, among message_id (the one being
    # answered) and those from `from` up to it (the visible window), where
    # this URL was written (compared normalized, see URLs); the newest if
    # several. nil if none: only such URLs may be put in a task that goes
    # out. The rest of the conversation is not searched.
    def url_source(url, message_id:, from: message_id)
      url = URLs.normalize(url) or return nil
      host = URI.parse(url).host
      pattern = "%#{host.gsub(/[\\%_]/) { "\\#{_1}" }}%"
      sync do
        @db.execute(<<~SQL, [[from, message_id].min, message_id, pattern])
          SELECT id, content FROM messages
          WHERE role = 'user' AND kind = 'chat' AND id BETWEEN ? AND ? AND content LIKE ? ESCAPE '\\'
          ORDER BY id DESC
        SQL
           .find { URLs.extract(_1["content"]).include?(url) }&.fetch("id")
      end
    end

    private

    def side_filter(outside)
      return "" if outside.nil?
      "AND mindset #{"NOT " if outside}IN (#{quoted(Mindsets::INSIDE.keys)})"
    end

    def quoted(list) = list.map { "'#{_1}'" }.join(", ")

    def task_row(h)
      r = row(h)
      return nil unless r
      %w[proposed content url_sources].each { r[_1] = r[_1] && JSON.parse(r[_1]) }
      r
    end

    def columns(table) = @db.execute("PRAGMA table_info(#{table})").map { _1["name"] }

    def add_column(table, name, type)
      @db.execute("ALTER TABLE #{table} ADD COLUMN #{name} #{type}") unless columns(table).include?(name)
    end

    # Links to research notes ("report_link", column report) became links to
    # documents.
    def migrate_documents_links
      cols = columns("messages")
      return if cols.include?("document")
      if cols.include?("report")
        @db.execute("ALTER TABLE messages RENAME COLUMN report TO document")
      else
        @db.execute("ALTER TABLE messages ADD COLUMN document TEXT")
      end
      @db.execute("UPDATE messages SET kind = 'document_link' WHERE kind = 'report_link'")
    end

    # research_cards (before tasks) become external research tasks with the
    # same ids, so jobs that name a card_id find their task. The old table
    # is kept, renamed, out of the way.
    def migrate_research_cards(logger)
      return unless @db.get_first_value("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'research_cards'")
      cols = columns("research_cards")
      rows = @db.execute("SELECT * FROM research_cards ORDER BY id")
      @db.transaction do
        rows.each do |c|
          sent = { "question" => c["question"], "queries" => JSON.parse(c["queries"] || "[]"), "urls" => JSON.parse(c["urls"] || "[]") }
          proposed = (c["requested"] && JSON.parse(c["requested"]) rescue nil) || sent
          @db.execute(<<~SQL, [c["id"], JSON.generate(proposed), c["status"] == "blocked" ? nil : JSON.generate(sent), c["requested_by"], c["origin"], c["origin_job_id"], c["reply_to"], c["status"], c["blocked_reason"], cols.include?("report_path") ? c["report_path"] : nil, c["result"], c["error"], c["created_at"], c["finished_at"]])
            INSERT OR IGNORE INTO tasks (id, scope, kind, proposed, content, requested_by, origin, origin_job_id, reply_to, status,
                                         blocked_reason, document, result, error, created_at, finished_at)
            VALUES (?, 'external', 'research', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
        end
        @db.execute("ALTER TABLE research_cards RENAME TO research_cards_migrated")
      end
      logger&.info("moved #{rows.size} research cards to tasks (the old table is kept as research_cards_migrated)")
    end

    # reminders (before tasks had a time) become todo tasks: a pending one
    # scheduled, a finished one done. A reminder job still waiting (or
    # interrupted) gets a one-off task of its own, from what its payload
    # says (Worker#adopt then gives it its input). The old table is kept,
    # renamed, out of the way.
    def migrate_reminders(logger)
      return unless @db.get_first_value("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'reminders'")
      rows = @db.execute("SELECT * FROM reminders ORDER BY id")
      jobs = if columns("jobs").include?("legacy_kind")
               @db.execute("SELECT * FROM jobs WHERE legacy_kind = 'reminder' AND status IN ('queued', 'running') ORDER BY id")
             else
               []
             end
      @db.transaction do
        rows.each do |r|
          migrated_todo(r["text"], requested_by: r["requested_by"], status: r["done_at"] ? "done" : "scheduled", due_at: r["due_at"],
                        repeat: r["repeat"], created_at: r["created_at"], finished_at: r["done_at"])
        end
        jobs.each do |j|
          p = j["payload"] ? JSON.parse(j["payload"]) : {}
          id = migrated_todo(p["text"].to_s, requested_by: p["requested_by"], status: "queued", due_at: p["due_at"], repeat: nil,
                             created_at: j["created_at"], finished_at: nil)
          payload = { "task_id" => id, "due_at" => p["due_at"], "late_minutes" => p["late_minutes"].to_i }
          @db.execute("UPDATE jobs SET payload = ? WHERE id = ?", [JSON.generate(payload), j["id"]])
        end
        @db.execute("ALTER TABLE reminders RENAME TO reminders_migrated")
      end
      logger&.info("moved #{rows.size} reminders to tasks (the old table is kept as reminders_migrated)")
    end

    # Jobs that named a kind: research runs outside and leaves a document;
    # a chat job replies to its message. The others waiting have no input
    # yet (Worker#adopt).
    def migrate_job_kinds
      @db.execute("UPDATE jobs SET mindset = 'research', answer_as = 'document' WHERE legacy_kind = 'research' AND mindset = 'assistant'")
      @db.execute("UPDATE jobs SET reply_to = message_id WHERE message_id > 0 AND reply_to IS NULL")
    end

    def migrated_todo(text, requested_by:, status:, due_at:, repeat:, created_at:, finished_at:)
      content = JSON.generate({ "text" => text })
      @db.execute(<<~SQL, [content, content, requested_by, status, due_at, repeat, created_at, finished_at])
        INSERT INTO tasks (scope, kind, proposed, content, requested_by, origin, status, due_at, repeat, tell, mindset, created_at, finished_at)
        VALUES ('internal', 'todo', ?, ?, ?, 'chat', ?, ?, ?, 'tell', 'assistant', ?, ?)
      SQL
      @db.last_insert_row_id
    end

    def row(h) = h && h.select { |k, _| k.is_a?(String) }

    def job_row(h)
      r = row(h)
      r["state"] = r["state"] && JSON.parse(r["state"])
      r["payload"] = r["payload"] && JSON.parse(r["payload"])
      r
    end

    JOB_SPEC = %i[input tainted answer_as tell reply_to].freeze

    # Call inside sync. spec: input, tainted, answer_as, tell, reply_to (see
    # the jobs table); a job answering a family message replies to it.
    def insert_job(message_id, mindset, payload, spec = {})
      unknown = spec.keys - JOB_SPEC
      raise ArgumentError, "unknown job fields: #{unknown.join(", ")}" unless unknown.empty?
      reply_to = spec.fetch(:reply_to) { message_id.positive? ? message_id : nil }
      @db.execute(<<~SQL, [message_id, mindset, spec[:input], spec[:tainted] ? 1 : 0, spec[:answer_as] || "reply", spec[:tell] || "tell", reply_to, payload && JSON.generate(payload), now])
        INSERT INTO jobs (message_id, mindset, input, tainted, answer_as, tell, reply_to, status, payload, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, 'queued', ?, ?)
      SQL
      @db.last_insert_row_id
    end
  end
end
