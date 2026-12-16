require "sqlite3"
require "json"
require "fileutils"
require "time"
require_relative "urls"

module Mio
  # SQLite store for everything the server keeps (see SCHEMA).
  # One connection shared behind a mutex: traffic is tiny, correctness matters more.
  class DB
    # A job's priority, the highest first (see Worker).
    PRIORITIES = %w[high middle low].freeze
    PRIORITY_RANK = "CASE priority #{PRIORITIES.each_with_index.map { "WHEN '#{_1}' THEN #{_2}" }.join(" ")} ELSE #{PRIORITIES.size} END"

    SCHEMA = <<~SQL
      -- The record: what each LLM session is made of, one entry at a time, as
      -- it happened (see Records). The chat is drawn from it; what is sent
      -- to a model is chosen from it (Agent). The old messages table, if a
      -- DB has one, is left as it was and no longer read.
      CREATE TABLE IF NOT EXISTS records (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id   INTEGER NOT NULL,          -- the session (a number; see Sessions)
        seq          INTEGER NOT NULL,          -- its place in the session, from 1
        role         TEXT NOT NULL,             -- user / assistant / tool (never system)
        content      TEXT,                      -- user: as written (the time is added when sent); assistant: what the model said ('' when nothing); tool: the result
        tool_calls   TEXT,                      -- assistant: JSON [{id, function: {name, arguments}}]
        tool_call_id TEXT,                      -- tool: the call it answers
        name         TEXT,                      -- tool: the tool's name
        speaker      TEXT,                      -- a user message: "user:<id>"
        speaker_name TEXT,
        user_id      INTEGER,
        job_id       INTEGER,                   -- the job that wrote it (NULL: a user message)
        created_at   TEXT NOT NULL,
        UNIQUE (session_id, seq)
      );
      -- Full-text index over what may be said (user and assistant records
      -- with content; searches keep to the conversation, see CONVERSATION).
      -- trigram works for Japanese, which has no spaces; terms shorter than 3
      -- characters fall back to LIKE (see search_records).
      CREATE VIRTUAL TABLE IF NOT EXISTS records_fts USING fts5(
        content, content='records', content_rowid='id', tokenize='trigram'
      );
      CREATE TRIGGER IF NOT EXISTS records_fts_insert AFTER INSERT ON records
      WHEN new.role IN ('user', 'assistant') AND COALESCE(new.content, '') != '' BEGIN
        INSERT INTO records_fts (rowid, content) VALUES (new.id, new.content);
      END;
      -- What happened in the house that the chat should hear of (see
      -- Chats#post_event). Delivered to the chat running then, as the result
      -- of fetch_events.
      CREATE TABLE IF NOT EXISTS events (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        kind         TEXT NOT NULL,             -- task_finished / task_question / credential_requested / credential_set / credential_revoked
        body         TEXT NOT NULL,             -- JSON
        created_at   TEXT NOT NULL,
        session_id   INTEGER,                   -- the chat session it was delivered to; NULL: not yet
        delivered_at TEXT
      );
      CREATE INDEX IF NOT EXISTS events_pending ON events(session_id, id);
      -- One run of one Mindset: an input (what it is to do) and the Mindset
      -- it runs with, decided when it is made (a task's Mindset when it starts).
      CREATE TABLE IF NOT EXISTS jobs (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        message_id  INTEGER NOT NULL,         -- no longer used (0); kept for older DBs
        mindset     TEXT NOT NULL,            -- the Mindset it runs with (Mindsets), decided by whoever made it; '' for a task's job until it starts (the Router chooses then)
        input       TEXT,                     -- what it takes in and is to do, when it is not a chat (Prompts); its session's first record
        priority    TEXT NOT NULL DEFAULT 'middle', -- high (the user's chat) / middle (tasks) / low (reserved: scheduled work); see Worker
        tell        TEXT NOT NULL DEFAULT 'tell', -- no longer used
        reply_to    INTEGER,                  -- no longer used
        status      TEXT NOT NULL,            -- queued / running / done / failed; a chat also waiting (for its next input), and failed is not its end (Chats)
        state       TEXT,                     -- JSON: what the job may open on the Web (WebTools); cleared when the job ends
        payload     TEXT,                     -- JSON {task_id} of the task it is for
        session     INTEGER,                  -- the session it runs in (a number; see Sessions); a chat's is set when it is made
        continues   INTEGER,                  -- the chat: the session before, joined with join_previous_session; the model sees that one first
        window_start INTEGER,                 -- the chat: the first record sent to the model (Agent#window)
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
        model             TEXT,               -- the endpoint's model at the time
        cached_tokens     INTEGER,            -- input tokens read from the provider's cache
        cost_usd          REAL                -- what the call cost; NULL: not known (no prices)
      );
      CREATE INDEX IF NOT EXISTS inferences_job ON inferences(job_id);
      CREATE INDEX IF NOT EXISTS inferences_started ON inferences(started_at);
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
      -- Work the user asked for (see Tasks). content is what the task
      -- works on.
      CREATE TABLE IF NOT EXISTS tasks (
        id             INTEGER PRIMARY KEY AUTOINCREMENT,
        content        TEXT NOT NULL,         -- JSON {question, urls}
        origin_job_id  INTEGER,               -- the chat job it was asked in
        reply_to       INTEGER,               -- the user message (records.id) it was asked after
        url_sources    TEXT,                  -- JSON {url => records.id of the user message it was pasted in}; stays inside
        status         TEXT NOT NULL,         -- queued / running / done / failed
        document       TEXT,                  -- the result's file name (see Documents)
        mindset        TEXT,                  -- the Mindset it ran with, chosen when it starts (Router)
        history        TEXT,                  -- JSON: the operations it has done, each once (Flow)
        error          TEXT,
        created_at     TEXT NOT NULL,
        finished_at    TEXT
      );
      -- The users who sign in with passkeys (see Auth). name is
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
        device       TEXT,                    -- the name the user gave the device when signing in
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
        status       TEXT NOT NULL,           -- requested / set / revoked / declined
        secret       TEXT,
        requested_at TEXT NOT NULL,
        set_by       TEXT,
        set_at       TEXT,
        expires_at   TEXT,
        revoked_at   TEXT,
        last_used_at TEXT
      );
      -- The internal audit (see Audit): what was decided or done that may
      -- be checked later, one kind per row. Appended only: never changed,
      -- never deleted, never expired. No secret and none of the users'
      -- text goes in detail. The old credential_uses table, if a DB has
      -- one, is left as it was and no longer read.
      CREATE TABLE IF NOT EXISTS audit (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        at           TEXT NOT NULL,
        kind         TEXT NOT NULL,           -- see Audit::KINDS
        session      INTEGER,                 -- the session it happened in (a number; see Sessions)
        task_id      INTEGER,                 -- the task it was for
        tool_call_id TEXT,                    -- the tool call it happened in (records.tool_calls' id)
        detail       TEXT NOT NULL            -- JSON
      );
      CREATE INDEX IF NOT EXISTS audit_kind ON audit(kind, id);
      CREATE TRIGGER IF NOT EXISTS audit_no_update BEFORE UPDATE ON audit BEGIN
        SELECT RAISE(ABORT, 'audit is append-only');
      END;
      CREATE TRIGGER IF NOT EXISTS audit_no_delete BEFORE DELETE ON audit BEGIN
        SELECT RAISE(ABORT, 'audit is append-only');
      END;
      CREATE TABLE IF NOT EXISTS meta (
        key   TEXT PRIMARY KEY,
        value TEXT
      );
    SQL

    def initialize(path)
      FileUtils.mkdir_p(File.dirname(path)) unless path == ":memory:"
      @db = SQLite3::Database.new(path)
      @db.results_as_hash = true
      @db.busy_timeout = 5000
      @db.execute("PRAGMA journal_mode=WAL") unless path == ":memory:"
      # A DB made by an older schema is not carried over: start a new one.
      @db.execute_batch(SCHEMA)
      @mutex = Mutex.new
    end

    def now = Time.now.iso8601(3)

    # Reentrant, so that atomically can call the DB's own methods.
    def sync(&) = @mutex.owned? ? yield : @mutex.synchronize(&)

    # Runs the block, calls of this DB in it included, as one transaction:
    # all of it is written, or none (a change and its audit row, Audit).
    def atomically(&) = sync { tx(&) }

    # --- records (see Records) ----------------------------------------------

    # Appends one record at the end of its session. tool_calls: [{id,
    # function: {name, arguments}}].
    def add_record(session_id:, role:, content: nil, tool_calls: nil, tool_call_id: nil, name: nil, speaker: nil,
                   speaker_name: nil, user_id: nil, job_id: nil)
      calls = tool_calls && !tool_calls.empty? ? JSON.generate(tool_calls) : nil
      sync do
        tx do
          seq = @db.get_first_value("SELECT COALESCE(MAX(seq), 0) + 1 FROM records WHERE session_id = ?", [session_id])
          @db.execute(<<~SQL, [session_id, seq, role, content, calls, tool_call_id, name, speaker, speaker_name, user_id, job_id, now])
            INSERT INTO records (session_id, seq, role, content, tool_calls, tool_call_id, name, speaker, speaker_name, user_id,
                                 job_id, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
        end
        record_row(@db.execute("SELECT * FROM records WHERE id = ?", [@db.last_insert_row_id]).first)
      end
    end

    def record(id) = sync { record_row(@db.execute("SELECT * FROM records WHERE id = ?", [id]).first) }

    # Records in id order: the latest `limit`, or those after `after`. Of
    # one session, or (chat_only) of the chat's sessions only.
    def records(after: nil, session: nil, chat_only: false, limit: 100)
      conds = []
      params = []
      if session
        conds << "session_id = ?"
        params << session
      end
      conds << "session_id IN (#{CHAT_SESSIONS})" if chat_only
      if after
        conds << "id > ?"
        params << after
      end
      where = conds.empty? ? "" : "WHERE #{conds.join(" AND ")}"
      sync do
        rows = if after
          @db.execute("SELECT * FROM records #{where} ORDER BY id LIMIT ?", [*params, limit])
        else
          @db.execute("SELECT * FROM (SELECT * FROM records #{where} ORDER BY id DESC LIMIT ?) ORDER BY id", [*params, limit])
        end
        rows.map { record_row(_1) }
      end
    end

    # Every record of these sessions, in id order.
    def session_records(ids)
      ids = Array(ids)
      return [] if ids.empty?
      sync do
        @db.execute("SELECT * FROM records WHERE session_id IN (#{(["?"] * ids.size).join(",")}) ORDER BY id", ids).map { record_row(_1) }
      end
    end

    def last_record(session_id)
      sync { record_row(@db.execute("SELECT * FROM records WHERE session_id = ? ORDER BY id DESC LIMIT 1", [session_id]).first) }
    end

    # The latest / first record of the session that was said (see SAID);
    # user: only user messages.
    def last_said(session_id, user: false)
      sync { record_row(@db.execute("SELECT * FROM records WHERE session_id = ? AND #{SAID} #{USER if user} ORDER BY id DESC LIMIT 1", [session_id]).first) }
    end

    def first_said(session_id, user: false)
      sync { record_row(@db.execute("SELECT * FROM records WHERE session_id = ? AND #{SAID} #{USER if user} ORDER BY id LIMIT 1", [session_id]).first) }
    end

    # Whether a user message came into the session after record `id`.
    def user_record_after?(session_id, id)
      sync { !@db.execute("SELECT 1 FROM records WHERE session_id = ? AND id > ? #{USER} LIMIT 1", [session_id, id]).empty? }
    end

    # What was said with id in [from, before), in id order. With limit, from
    # the last `limit` user messages on (and what was said after the first
    # of them).
    def said_records(before:, from: 0, limit: nil)
      sync do
        if limit
          first = @db.execute("SELECT id FROM records WHERE #{SAID} #{USER} AND id >= ? AND id < ? ORDER BY id DESC LIMIT 1 OFFSET ?",
                              [from, before, limit - 1]).first
          from = first["id"] if first
        end
        @db.execute("SELECT * FROM records WHERE #{SAID} AND id >= ? AND id < ? ORDER BY id", [from, before]).map { record_row(_1) }
      end
    end

    # What was said around record `id`: up to `before` records up to it (it
    # included), and up to `after` records after it, in id order.
    def said_around(id, before:, after:)
      sync do
        earlier = @db.execute("SELECT * FROM records WHERE #{SAID} AND id <= ? ORDER BY id DESC LIMIT ?", [id, before]).reverse
        later = @db.execute("SELECT * FROM records WHERE #{SAID} AND id > ? ORDER BY id LIMIT ?", [id, after])
        (earlier + later).map { record_row(_1) }
      end
    end

    # How many user messages there are before the given id, and when the
    # oldest of them was written.
    def said_summary(before:)
      sync do
        r = @db.execute("SELECT COUNT(*) AS n, MIN(created_at) AS oldest FROM records WHERE #{SAID} #{USER} AND id < ?", [before]).first
        { count: r["n"], oldest_at: r["oldest"] }
      end
    end

    # What was said (both sides) before `before`, matching any of the terms.
    # Records matching more terms come first, then newer ones.
    def search_records(terms, before:, limit:)
      return [] if terms.empty?
      conds = []
      params = []
      terms.each do |t|
        if t.length >= 3
          conds << "(r.id IN (SELECT rowid FROM records_fts WHERE records_fts MATCH ?))"
          params << %("#{t.gsub('"', '""')}")
        else
          conds << "(r.content LIKE ? ESCAPE '\\')"
          params << "%#{t.gsub(/[\\%_]/) { "\\#{_1}" }}%"
        end
      end
      sync do
        @db.execute(<<~SQL, [*params, before, limit]).map { record_row(_1.except("score")) }
          SELECT * FROM (
            SELECT r.*, (#{conds.join(" + ")}) AS score FROM records r
            WHERE #{SAID} AND r.id < ?
          ) WHERE score > 0
          ORDER BY score DESC, id DESC LIMIT ?
        SQL
      end
    end

    # --- events (see Chats) ---------------------------------------------------

    def add_event(kind, body)
      sync do
        @db.execute("INSERT INTO events (kind, body, created_at) VALUES (?, ?, ?)", [kind, JSON.generate(body), now])
        event_row(@db.execute("SELECT * FROM events WHERE id = ?", [@db.last_insert_row_id]).first)
      end
    end

    def pending_events? = sync { !@db.execute("SELECT 1 FROM events WHERE session_id IS NULL LIMIT 1").empty? }

    # The events not delivered yet, marked delivered to this session, in one
    # transaction (each is delivered once).
    def take_events(session_id)
      sync do
        rows = []
        tx do
          rows = @db.execute("SELECT * FROM events WHERE session_id IS NULL ORDER BY id")
          @db.execute("UPDATE events SET session_id = ?, delivered_at = ? WHERE session_id IS NULL AND id <= ?",
                      [session_id, now, rows.last["id"]]) unless rows.empty?
        end
        rows.map { event_row(_1) }
      end
    end

    def events = sync { @db.execute("SELECT * FROM events ORDER BY id").map { event_row(_1) } }

    # --- meta ---------------------------------------------------------------

    def meta(key) = sync { @db.get_first_value("SELECT value FROM meta WHERE key = ?", [key]) }

    def set_meta(key, value)
      sync { @db.execute("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [key, value.to_s]) }
    end

    # --- jobs ---------------------------------------------------------------

    # mindset: the name of the Mindset it goes to, decided by whoever makes
    # the job; never guessed here. spec: its input and the rest (insert_job).
    # Returns the job's id.
    def enqueue(mindset:, payload: nil, **spec)
      sync { insert_job(mindset, payload, spec) }
    end

    # A queued job, marked running atomically. priorities: only jobs of
    # these, the highest first (Worker); nil: any. Oldest first within one
    # priority.
    def claim_job(priorities: nil)
      by = priorities ? "AND priority IN (#{quoted(PRIORITIES & priorities)}) ORDER BY #{PRIORITY_RANK}, id" : "ORDER BY id"
      sync do
        job = @db.execute("SELECT * FROM jobs WHERE status = 'queued' #{by} LIMIT 1").first
        next nil unless job
        @db.execute("UPDATE jobs SET status = 'running', started_at = COALESCE(started_at, ?), error = NULL WHERE id = ?",
                    [now, job["id"]])
        job_row(@db.execute("SELECT * FROM jobs WHERE id = ?", [job["id"]]).first)
      end
    end

    # A task's job's Mindset, once the Router has chosen it.
    def set_job_mindset(id, name) = sync { @db.execute("UPDATE jobs SET mindset = ? WHERE id = ?", [name, id]) }

    def save_job_state(id, state)
      sync { @db.execute("UPDATE jobs SET state = ? WHERE id = ?", [JSON.generate(state), id]) }
    end

    # The checkpoint is only for resuming: an ended job does not keep it.
    def finish_job(id, status:, error: nil)
      sync { @db.execute("UPDATE jobs SET status = ?, error = ?, finished_at = ?, state = NULL WHERE id = ?", [status, error, now, id]) }
    end

    # A chat that has answered everything waits for its next input
    # (running -> waiting); false when it was not running.
    def rest_job(id)
      sync do
        @db.execute("UPDATE jobs SET status = 'waiting', finished_at = ? WHERE id = ? AND status = 'running'", [now, id])
        @db.changes == 1
      end
    end

    # A chat done with its run: queued again when there is input it has not
    # answered (its session ends with a user message or a tool result, or
    # an event waits), else waiting; decided and set in one statement, so
    # nobody sees it waiting with input left. awaiting: the call it waits
    # on for the users' answer (Records.awaited_call): see rest_awaiting.
    # Returns the new status, or nil when it was not running.
    def rest_chat(id, session_id, awaiting: nil)
      return rest_awaiting(id, session_id, awaiting) if awaiting
      sync do
        @db.execute(<<~SQL, [session_id, session_id, now, id])
          UPDATE jobs SET finished_at = ?3, status = CASE
            WHEN (SELECT role FROM records WHERE session_id = ?1 ORDER BY id DESC LIMIT 1) IN ('user', 'tool')
              OR EXISTS (SELECT 1 FROM events WHERE session_id IS NULL) THEN 'queued'
            ELSE 'waiting' END
          WHERE id = ?4 AND status = 'running'
        SQL
        @db.changes == 1 ? @db.get_first_value("SELECT status FROM jobs WHERE id = ?", [id]) : nil
      end
    end

    # A job (the chat, or a task's) that waits for the users' answer to
    # `call` (Records.awaited_call): only that answer is input to it (the
    # call's result, or a user message after it), whatever else waits.
    # Waiting until it comes; queued when it came while the job ran.
    # Decided and set in one statement, as rest_chat. Returns the new
    # status, or nil when it was not running.
    def rest_awaiting(id, session_id, call)
      sync do
        @db.execute(<<~SQL, [session_id, call["record_id"], call["id"], now, id])
          UPDATE jobs SET finished_at = ?4, status = CASE
            WHEN EXISTS (SELECT 1 FROM records WHERE session_id = ?1 AND id > ?2 AND role = 'user')
              OR EXISTS (SELECT 1 FROM records WHERE session_id = ?1 AND role = 'tool' AND tool_call_id = ?3) THEN 'queued'
            ELSE 'waiting' END
          WHERE id = ?5 AND status = 'running'
        SQL
        @db.changes == 1 ? @db.get_first_value("SELECT status FROM jobs WHERE id = ?", [id]) : nil
      end
    end

    # A chat with new input goes back to the queue (waiting / failed ->
    # queued); false when it was not waiting for it (running or ended).
    def wake_job(id)
      sync do
        @db.execute("UPDATE jobs SET status = 'queued' WHERE id = ? AND status IN ('waiting', 'failed')", [id])
        @db.changes == 1
      end
    end

    # The newest chat job that has not ended (queued / running / waiting /
    # failed), or nil.
    def latest_chat_job
      sync do
        r = @db.execute("SELECT * FROM jobs WHERE #{CHAT_JOB} AND status != 'done' ORDER BY id DESC LIMIT 1").first
        r && job_row(r)
      end
    end

    # Ends the chat jobs that have not ended, but `except` (a new chat
    # took over; a running one ends when it next rests).
    def end_chat_jobs(except:)
      sync do
        @db.execute("UPDATE jobs SET status = 'done', finished_at = ? WHERE #{CHAT_JOB} AND status IN ('queued', 'waiting', 'failed') AND id != ?",
                    [now, except])
      end
    end

    def job(id) = sync { (r = @db.execute("SELECT * FROM jobs WHERE id = ?", [id]).first) && job_row(r) }

    # Tasks' jobs that have not ended (queued / running / waiting), oldest first.
    def open_task_jobs
      sync do
        @db.execute("SELECT * FROM jobs WHERE json_extract(payload, '$.task_id') IS NOT NULL " \
                    "AND status IN ('queued', 'running', 'waiting') ORDER BY id").map { job_row(_1) }
      end
    end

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

    # How many jobs are running, queued, and failed since `since` (an
    # ISO8601 time); counts only. A chat waiting for input is none of them.
    def job_counts(since:)
      sync do
        r = @db.execute(<<~SQL, [since]).first
          SELECT SUM(status = 'running') AS running, SUM(status = 'queued') AS queued,
                 SUM(status = 'failed' AND COALESCE(finished_at, created_at) >= ?) AS failed
          FROM jobs
        SQL
        %w[running queued failed].to_h { [_1, r[_1].to_i] }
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

    # A job given up for a more urgent one goes back to the queue, keeping
    # its checkpoint; false when it was not running any more (it ended).
    def requeue_job(id)
      sync do
        @db.execute("UPDATE jobs SET status = 'queued' WHERE id = ? AND status = 'running'", [id])
        @db.changes == 1
      end
    end

    # Jobs waiting to run.
    def queued_count = sync { @db.get_first_value("SELECT COUNT(*) FROM jobs WHERE status = 'queued'") }

    # Tasks' jobs waiting or running.
    def task_job_count
      sync { @db.get_first_value("SELECT COUNT(*) FROM jobs WHERE status IN ('queued', 'running') AND payload IS NOT NULL") }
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
    # A session is only a number: records, log lines and jobs carry it.
    # What there is to know of one is its jobs'.

    # A new session's number.
    def new_session
      sync do
        @db.execute("INSERT INTO meta (key, value) VALUES ('last_session', '1') ON CONFLICT(key) DO UPDATE SET value = CAST(value AS INTEGER) + 1")
        @db.get_first_value("SELECT value FROM meta WHERE key = 'last_session'").to_i
      end
    end

    def set_job_session(job_id, session_id)
      sync { @db.execute("UPDATE jobs SET session = ? WHERE id = ?", [session_id, job_id]) }
    end

    # When the session started: when its first job was made.
    def session_started_at(id) = sync { @db.get_first_value("SELECT MIN(created_at) FROM jobs WHERE session = ?", [id]) }

    # The chat session just before this one: {id, started_at}, or nil.
    def previous_chat_session(id)
      sync do
        prev = @db.get_first_value("SELECT MAX(session) FROM jobs WHERE #{CHAT_JOB} AND session < ?", [id])
        prev && { "id" => prev, "started_at" => @db.get_first_value("SELECT MIN(created_at) FROM jobs WHERE session = ?", [prev]) }
      end
    end

    # Whether the chat runs in this session (a job with the chat Mindset).
    def chat_session?(id)
      sync { !@db.execute("SELECT 1 FROM jobs WHERE session = ? AND #{CHAT_JOB} LIMIT 1", [id]).empty? }
    end

    # The chat session this one continues (join_previous_session), or nil.
    def session_continues(id) = sync { @db.get_first_value("SELECT MAX(continues) FROM jobs WHERE session = ? AND #{CHAT_JOB}", [id]) }

    # Whether a chat session continues this one.
    def continued?(id) = sync { !@db.execute("SELECT 1 FROM jobs WHERE continues = ? LIMIT 1", [id]).empty? }

    # The chat in session `id` continues `prev` from now on (join_previous_session).
    def continue_session(id, prev)
      sync { @db.execute("UPDATE jobs SET continues = ?, window_start = NULL WHERE session = ? AND #{CHAT_JOB}", [prev, id]) }
    end

    # The first record the chat in this session sends to the model (Agent#window), or nil.
    def window_start(id) = sync { @db.get_first_value("SELECT MAX(window_start) FROM jobs WHERE session = ? AND #{CHAT_JOB}", [id]) }

    def set_window_start(id, record_id)
      sync { @db.execute("UPDATE jobs SET window_start = ? WHERE session = ? AND #{CHAT_JOB}", [record_id, id]) }
    end

    # Each session that has jobs, newest first: its first job (first_job:
    # the job row), when it started and when its last job ended.
    def sessions_with_jobs(ids)
      ids = ids.compact.uniq
      return [] if ids.empty?
      sync do
        @db.execute(<<~SQL, ids).map do |r|
          SELECT session AS id, MIN(id) AS first_job_id, MIN(created_at) AS started_at,
                 MAX(COALESCE(finished_at, started_at, created_at)) AS ended_at
          FROM jobs WHERE session IN (#{(["?"] * ids.size).join(",")}) GROUP BY session ORDER BY session DESC
        SQL
          first = @db.execute("SELECT * FROM jobs WHERE id = ?", [r["first_job_id"]]).first
          row(r).except("first_job_id").merge("first_job" => job_row(first).except("state"))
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

    # A task, queued with its job in the same transaction: input says what
    # it is to do; its Mindset is chosen when it starts (mindset ''). history:
    # what it has done already (Flow). url_sources: {url => message id},
    # where each URL of the task was pasted. Returns the task.
    def add_task(content:, input:, history: [], mindset: "", origin_job_id: nil, reply_to: nil, url_sources: nil)
      sources = url_sources && !url_sources.empty? ? JSON.generate(url_sources) : nil
      values = [JSON.generate(content), origin_job_id, reply_to, sources, JSON.generate(history.map(&:to_s)), now]
      sync do
        id = nil
        tx do
          @db.execute(<<~SQL, values)
            INSERT INTO tasks (content, origin_job_id, reply_to, url_sources, history, status, created_at)
            VALUES (?, ?, ?, ?, ?, 'queued', ?)
          SQL
          id = @db.last_insert_row_id
          insert_job(mindset, { "task_id" => id }, input: input)
        end
        task_row(@db.execute("SELECT * FROM tasks WHERE id = ?", [id]).first)
      end
    end

    def task(id) = sync { task_row(@db.execute("SELECT * FROM tasks WHERE id = ?", [id]).first) }

    def start_task(id) = sync { @db.execute("UPDATE tasks SET status = 'running' WHERE id = ?", [id]) }

    def set_task_mindset(id, name) = sync { @db.execute("UPDATE tasks SET mindset = ? WHERE id = ?", [name, id]) }

    # The operations the task has done (Flow), as symbols.
    def task_history(id)
      sync do
        text = @db.get_first_value("SELECT history FROM tasks WHERE id = ?", [id])
        text ? JSON.parse(text).map(&:to_sym) : []
      end
    end

    def set_task_history(id, ops) = sync { @db.execute("UPDATE tasks SET history = ? WHERE id = ?", [JSON.generate(ops.map(&:to_s)), id]) }

    # How many tasks the job created since `since` (an ISO8601 time: when
    # the input it is answering came).
    def tasks_since(job_id, since)
      sync { @db.get_first_value("SELECT COUNT(*) FROM tasks WHERE origin_job_id = ? AND created_at >= ?", [job_id, since]) }
    end

    # Ends the task (done / failed); with job_id, its job too (it ends with
    # the task).
    def end_task(task_id, status:, error: nil, job_id: nil)
      sync do
        tx do
          t = now
          @db.execute("UPDATE tasks SET status = ?, error = ?, finished_at = ? WHERE id = ?", [status, error, t, task_id])
          if job_id
            @db.execute("UPDATE jobs SET status = ?, error = ?, finished_at = ?, state = NULL WHERE id = ?",
                        [status == "done" ? "done" : "failed", error, t, job_id])
          end
        end
      end
    end

    ACTIVE_TASK = %w[queued running].freeze
    ENDED_TASK = %w[done failed].freeze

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

    # A job's task.
    def self.task_id(payload) = payload.is_a?(Hash) ? payload["task_id"] : nil

    # The latest job of a task (the one that ran it), or nil.
    def task_job(task_id)
      sync do
        r = @db.execute("SELECT * FROM jobs WHERE json_extract(payload, '$.task_id') = ? ORDER BY id DESC LIMIT 1", [task_id]).first
        r && job_row(r)
      end
    end

    # --- credentials (see Credentials) ------------------------------------

    def credential(name) = sync { row(@db.execute("SELECT * FROM credentials WHERE name = ?", [name]).first) }

    def credentials = sync { @db.execute("SELECT * FROM credentials ORDER BY id").map { row(_1) } }

    # A slot waiting for a value; asking again starts it over (no value).
    def request_credential(name:, spec:, purpose:)
      sync do
        @db.execute(<<~SQL, [name, JSON.generate(spec), purpose, now])
          INSERT INTO credentials (name, spec, purpose, status, requested_at) VALUES (?, ?, ?, 'requested', ?)
          ON CONFLICT(name) DO UPDATE SET spec = excluded.spec, purpose = excluded.purpose, status = 'requested',
            requested_at = excluded.requested_at, secret = NULL, set_by = NULL,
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

    # The user will not enter it; false when it was not asked for.
    def decline_credential(name)
      sync do
        @db.execute("UPDATE credentials SET status = 'declined' WHERE name = ? AND status = 'requested'", [name])
        @db.changes == 1
      end
    end

    def touch_credential(name) = sync { @db.execute("UPDATE credentials SET last_used_at = ? WHERE name = ?", [now, name]) }

    # --- the audit (see Audit) ------------------------------------------

    # Appends one row; there is nothing to change or delete one.
    def add_audit(kind:, detail:, session: nil, task_id: nil, tool_call_id: nil)
      sync do
        @db.execute("INSERT INTO audit (at, kind, session, task_id, tool_call_id, detail) VALUES (?, ?, ?, ?, ?, ?)",
                    [now, kind, session, task_id, tool_call_id, JSON.generate(detail)])
        @db.last_insert_row_id
      end
    end

    # Audit rows in id order: of one kind (or all), those after `after`.
    def audit(kind: nil, after: 0, limit: 1000)
      sync do
        rows = if kind
          @db.execute("SELECT * FROM audit WHERE kind = ? AND id > ? ORDER BY id LIMIT ?", [kind, after, limit])
        else
          @db.execute("SELECT * FROM audit WHERE id > ? ORDER BY id LIMIT ?", [after, limit])
        end
        rows.map { |h| row(h).merge("detail" => JSON.parse(h["detail"])) }
      end
    end

    # The names of who has spoken here, and of the users: they never leave
    # the house.
    def speaker_names
      sync do
        spoken = @db.execute("SELECT DISTINCT speaker_name FROM records WHERE 1 #{USER}").map { _1["speaker_name"] }
        users = @db.execute("SELECT name FROM users").map { _1["name"] }
        (spoken + users).compact.uniq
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
        tx do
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
        tx do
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

    # The id of the user message (a record), among message_id (the latest
    # one) and those from `from` up to it (the visible window), where this
    # URL was written (compared normalized, see URLs); the newest if
    # several. nil if none: only such URLs may be put in a task that goes
    # out. The rest of the conversation is not searched.
    def url_source(url, message_id:, from: message_id)
      url = URLs.normalize(url) or return nil
      host = URI.parse(url).host
      pattern = "%#{host.gsub(/[\\%_]/) { "\\#{_1}" }}%"
      sync do
        @db.execute(<<~SQL, [[from, message_id].min, message_id, pattern])
          SELECT id, content FROM records
          WHERE 1 #{USER} AND id BETWEEN ? AND ? AND content LIKE ? ESCAPE '\\'
          ORDER BY id DESC
        SQL
           .find { URLs.extract(_1["content"]).include?(url) }&.fetch("id")
      end
    end

    private

    # The chat's jobs: those with the chat Mindset (Mindsets::CHAT), and the
    # sessions they run in.
    CHAT_JOB = "mindset = 'chat'"
    CHAT_SESSIONS = "SELECT session FROM jobs WHERE #{CHAT_JOB} AND session IS NOT NULL"
    # What was said: in the chat, a user message (user) or what Mio said
    # (assistant), with content. Any other record is not part of the
    # conversation (a tool call with nothing said, a result, another job's).
    SAID = "(session_id IN (#{CHAT_SESSIONS}) AND role IN ('user', 'assistant') AND COALESCE(content, '') != '')"
    # User messages only: the chat's user records.
    USER = "AND session_id IN (#{CHAT_SESSIONS}) AND role = 'user'"
    private_constant :CHAT_JOB, :CHAT_SESSIONS, :SAID, :USER

    def quoted(list) = list.map { "'#{_1}'" }.join(", ")

    # A transaction, or within atomically's, a part of it. => the block's
    # value (SQLite3's transaction gives true).
    def tx
      return yield if @db.transaction_active?
      result = nil
      @db.transaction { result = yield }
      result
    end

    def task_row(h)
      r = row(h)
      return nil unless r
      %w[content url_sources history].each { r[_1] = r[_1] && JSON.parse(r[_1]) }
      r
    end

    def row(h) = h && h.select { |k, _| k.is_a?(String) }

    def record_row(h)
      r = row(h)
      return nil unless r
      r["tool_calls"] = r["tool_calls"] && JSON.parse(r["tool_calls"])
      r
    end

    def event_row(h)
      r = row(h)
      r && r.merge("body" => JSON.parse(r["body"]))
    end

    def job_row(h)
      r = row(h)
      r["state"] = r["state"] && JSON.parse(r["state"])
      r["payload"] = r["payload"] && JSON.parse(r["payload"])
      r
    end

    JOB_SPEC = %i[input session priority].freeze

    # Call inside sync. spec: input, session, priority (default
    # middle; see the jobs table). Returns the job's id.
    def insert_job(mindset, payload, spec = {})
      unknown = spec.keys - JOB_SPEC
      raise ArgumentError, "unknown job fields: #{unknown.join(", ")}" unless unknown.empty?
      priority = spec[:priority] || "middle"
      raise ArgumentError, "priority: #{priority} (#{PRIORITIES.join(" / ")})" unless PRIORITIES.include?(priority)
      @db.execute(<<~SQL, [mindset, spec[:input], priority, spec[:session], payload && JSON.generate(payload), now])
        INSERT INTO jobs (message_id, mindset, input, priority, session, status, payload, created_at)
        VALUES (0, ?, ?, ?, ?, 'queued', ?, ?)
      SQL
      @db.last_insert_row_id
    end
  end
end
