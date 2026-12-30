require "sqlite3"
require "json"
require "fileutils"
require "time"
require_relative "urls"
require_relative "id"
require_relative "jobs"

module Mio
  # SQLite store for everything the server keeps (see SCHEMA).
  # One connection shared behind a mutex: traffic is tiny, correctness matters more.
  #
  # What runs now is not kept here: the jobs are in memory (Jobs, the
  # one of this DB: jobs), made from the tasks and the records.
  class DB
    # A job's priority, the highest first (see Worker).
    PRIORITIES = Jobs::PRIORITIES

    SCHEMA = <<~SQL
      -- The record: what each LLM session is made of, one entry at a time, as
      -- it happened (see Records). The chat is drawn from it; what is sent
      -- to a model is chosen from it (Agent).
      -- Every id is one of Mio's (ID): a UUIDv7, given in order, so ordering
      -- by id is ordering by when each was made: a session's records are in
      -- id order. A session is referred to as session_id in every table.
      CREATE TABLE IF NOT EXISTS records (
        id           TEXT PRIMARY KEY NOT NULL,
        session_id   TEXT NOT NULL,             -- the session (an id; see Sessions)
        role         TEXT NOT NULL,             -- user / assistant / tool (never system)
        content      TEXT,                      -- user: as written (the time is added when sent); assistant: what the model said ('' when nothing); tool: the result
        tool_calls   TEXT,                      -- assistant: JSON [{id, function: {name, arguments}}]
        tool_call_id TEXT,                      -- tool: the call it answers
        name         TEXT,                      -- tool: the tool's name
        resumed      INTEGER,                   -- tool: 1 when its tool gave it as the job ran again, after the call waited (Agent#resume_calls); else NULL
        user_id      TEXT,                      -- a user message: users.id of who wrote it
        speaker_name TEXT,                      -- a user message: their name as it was then (the model was told it; records are never changed)
        hidden_from_models TEXT,                -- JSON object: never sent to a model; the server's code and the users' apps read it (Records)
        created_at   TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS records_session ON records(session_id, id);
      -- Appended only (Chats): never changed, never taken back. records_fts
      -- is kept on insert alone, which this keeps true.
      CREATE TRIGGER IF NOT EXISTS records_no_update BEFORE UPDATE ON records BEGIN
        SELECT RAISE(ABORT, 'records are append-only');
      END;
      CREATE TRIGGER IF NOT EXISTS records_no_delete BEFORE DELETE ON records BEGIN
        SELECT RAISE(ABORT, 'records are append-only');
      END;
      -- Full-text index over what may be said (user and assistant records
      -- with content; searches keep to the chat, see SAID).
      -- trigram works for Japanese, which has no spaces; terms shorter than 3
      -- characters fall back to LIKE (see search_records). FTS5 keys on an
      -- integer: the records' rowid, which nothing else uses.
      CREATE VIRTUAL TABLE IF NOT EXISTS records_fts USING fts5(
        content, content='records', tokenize='trigram'
      );
      CREATE TRIGGER IF NOT EXISTS records_fts_insert AFTER INSERT ON records
      WHEN new.role IN ('user', 'assistant') AND COALESCE(new.content, '') != '' BEGIN
        INSERT INTO records_fts (rowid, content) VALUES (new.rowid, new.content);
      END;
      -- What happened in the house that the chat should hear of (see
      -- Chats#post_event). Delivered to the chat running then, as the result
      -- of fetch_events.
      CREATE TABLE IF NOT EXISTS events (
        id           TEXT PRIMARY KEY NOT NULL,
        kind         TEXT NOT NULL,             -- task_finished / task_question / credential_requested / credential_set / credential_revoked / declassify_asked / endorse_asked
        body         TEXT NOT NULL,             -- JSON
        created_at   TEXT NOT NULL,
        session_id   TEXT,                      -- the chat session it was delivered to; NULL: not yet
        delivered_at TEXT,
        tool_call_id TEXT                       -- the call that posted it (its tool finds it so); not in body: the chat does not read it
      );
      CREATE INDEX IF NOT EXISTS events_pending ON events(session_id, id);
      -- One call to a model (see Inferences), with the session it was made
      -- for (a task's, the Router's choice for it included; NULL: none).
      CREATE TABLE IF NOT EXISTS inferences (
        id                TEXT PRIMARY KEY NOT NULL,
        session_id        TEXT,
        stage             TEXT,               -- Inferences::STAGES: tools (one step of a job: it may end in tool calls or the answer, as records say) / route (the Router)
        llm               TEXT NOT NULL,      -- the endpoint's name in llms
        started_at        TEXT NOT NULL,
        duration_ms       INTEGER,
        input_tokens      INTEGER,
        output_tokens     INTEGER,
        generation_ms     INTEGER,            -- time spent producing the output; the whole call's when the client cannot tell them apart (OpenAICompatible)
        tokens_per_second REAL,               -- output_tokens / generation_ms
        model             TEXT,               -- the endpoint's model at the time
        cached_tokens     INTEGER,            -- input tokens read from the provider's cache
        cost_usd          REAL                -- what the call cost; NULL: not known (no prices)
      );
      CREATE INDEX IF NOT EXISTS inferences_started ON inferences(started_at);
      -- What the server logged (Logs::Recorder), with the session it was
      -- logged in (NULL: outside any). Deleted after logs.keep_days.
      CREATE TABLE IF NOT EXISTS logs (
        id         TEXT PRIMARY KEY NOT NULL,
        created_at TEXT NOT NULL,
        level      TEXT NOT NULL,             -- debug / info / warn / error / fatal
        session_id TEXT,
        text       TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS logs_session ON logs(session_id, id);
      CREATE INDEX IF NOT EXISTS logs_created ON logs(created_at);
      -- Work the user asked for (see Tasks). content is what the task
      -- works on. A session that is no task's is the chat's (TASK_SESSIONS, CHAT).
      CREATE TABLE IF NOT EXISTS tasks (
        id             TEXT PRIMARY KEY NOT NULL,
        content        TEXT NOT NULL,         -- JSON {question, urls}
        session_id     TEXT,                  -- the session it runs in, given when it is made (see Sessions)
        origin_session TEXT,                  -- the session it was asked in (the chat's)
        origin_call    TEXT,                  -- the tool call (start_task) that asked for it
        reply_to       TEXT,                  -- the user message (records.id) it was asked after
        url_sources    TEXT,                  -- JSON {url => records.id of the user message it was pasted in}; stays inside
        status         TEXT NOT NULL,         -- queued / running / done / failed
        mindset        TEXT,                  -- the Mindset it runs with, chosen when it starts (Router)
        attribute      TEXT,                  -- JSON: the states it is in (Flow); its changes are in the audit
        state          TEXT,                  -- JSON: what it may open on the Web (tools/web.rb); cleared when it ends
        error          TEXT,
        created_at     TEXT NOT NULL,
        started_at     TEXT,                  -- when it first started (a Mindset's timeout_seconds counts from it)
        finished_at    TEXT
      );
      -- The users who sign in with passkeys (see Auth). name is
      -- what the chat and the model call them; webauthn_id is the user
      -- handle stored in their passkeys (base64url, random).
      CREATE TABLE IF NOT EXISTS users (
        id          TEXT PRIMARY KEY NOT NULL,
        name        TEXT NOT NULL UNIQUE,
        webauthn_id TEXT NOT NULL UNIQUE,
        created_at  TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS passkeys (
        id            TEXT PRIMARY KEY NOT NULL,
        user_id       TEXT NOT NULL,
        credential_id TEXT NOT NULL UNIQUE,   -- base64url
        public_key    TEXT NOT NULL,          -- COSE key, base64url
        sign_count    INTEGER NOT NULL DEFAULT 0,
        created_at    TEXT NOT NULL,
        last_used_at  TEXT
      );
      -- Bearer tokens of the app. Only the SHA-256 of a token is kept.
      CREATE TABLE IF NOT EXISTS auth_tokens (
        id           TEXT PRIMARY KEY NOT NULL,
        user_id      TEXT NOT NULL,
        token_hash   TEXT NOT NULL UNIQUE,
        device       TEXT,                    -- the name the user gave the device when signing in
        created_at   TEXT NOT NULL,
        last_used_at TEXT NOT NULL
      );
      -- One-use invitations to register a passkey. Only the SHA-256 of the code is kept.
      CREATE TABLE IF NOT EXISTS invites (
        id         TEXT PRIMARY KEY NOT NULL,
        code_hash  TEXT NOT NULL UNIQUE,
        created_by TEXT,                      -- users.id; NULL: made with bin/mio-user
        for_user   TEXT,                      -- users.id: adds a passkey to this user (bin/mio-user invite ID); NULL: a new user
        created_at TEXT NOT NULL,
        expires_at TEXT NOT NULL,
        used_by    TEXT,                      -- users.id of who registered with it
        used_at    TEXT
      );
      -- Values the users gave that only the code using them reads (see
      -- Secrets): the one there is now for each name, none when removed.
      -- spec: JSON of what it may be used for (a credential's slot); sealed:
      -- the value, encrypted and bound to name and spec. Nothing returns
      -- sealed.
      CREATE TABLE IF NOT EXISTS secrets (
        name         TEXT PRIMARY KEY NOT NULL,
        spec         TEXT NOT NULL,
        sealed       TEXT NOT NULL,
        set_by       TEXT,                    -- users.id of who set it
        set_at       TEXT NOT NULL,
        expires_at   TEXT,
        last_used_at TEXT
      );
      -- The internal audit (see Audit): what was decided or done that may
      -- be checked later, one kind per row. Appended only: never changed,
      -- never deleted, never expired. No secret and none of the users'
      -- text goes in detail.
      CREATE TABLE IF NOT EXISTS audit (
        id           TEXT PRIMARY KEY NOT NULL,
        created_at   TEXT NOT NULL,
        kind         TEXT NOT NULL,           -- see Audit::KINDS
        session_id   TEXT,                    -- the session it happened in (see Sessions)
        task_id      TEXT,                    -- the task it was for
        tool_call_id TEXT,                    -- the tool call it happened in (records.tool_calls' id)
        detail       TEXT NOT NULL            -- JSON
      );
      CREATE INDEX IF NOT EXISTS audit_kind ON audit(kind, id);
      CREATE INDEX IF NOT EXISTS audit_session ON audit(session_id, kind);
      CREATE TRIGGER IF NOT EXISTS audit_no_update BEFORE UPDATE ON audit BEGIN
        SELECT RAISE(ABORT, 'audit is append-only');
      END;
      CREATE TRIGGER IF NOT EXISTS audit_no_delete BEFORE DELETE ON audit BEGIN
        SELECT RAISE(ABORT, 'audit is append-only');
      END;
      CREATE INDEX IF NOT EXISTS inferences_session ON inferences(session_id);
      CREATE INDEX IF NOT EXISTS tasks_session ON tasks(session_id);
      -- What a tool keeps for one of its calls (see Tools#memo) until the
      -- call has its result: what it did, what it holds while it waits.
      -- Never given to a model. Deleted with the call's result written
      -- (add_record), or with its task ended (end_task).
      CREATE TABLE IF NOT EXISTS tool_memos (
        session_id   TEXT NOT NULL,
        tool_call_id TEXT NOT NULL,
        data         TEXT NOT NULL,           -- JSON object: the tool's own
        updated_at   TEXT NOT NULL,
        PRIMARY KEY (session_id, tool_call_id)
      );
    SQL

    # What runs now (Jobs): in memory, one per DB.
    attr_reader :jobs

    # A DB made by an earlier schema is not carried over: nothing has been
    # released, so such a DB is removed by hand. clock: the time rows are
    # stamped with.
    def initialize(path, clock: -> { Time.now })
      @clock = clock
      FileUtils.mkdir_p(File.dirname(path)) unless path == ":memory:"
      @db = SQLite3::Database.new(path)
      @db.results_as_hash = true
      @db.busy_timeout = 5000
      @db.execute("PRAGMA journal_mode=WAL") unless path == ":memory:"
      @db.execute_batch(SCHEMA)
      @mutex = Mutex.new
      @jobs = Jobs.new(self)
      held_ids.each { ID.past(_1) }
    end

    def now = @clock.call.iso8601(3)

    # Reentrant, so that atomically can call the DB's own methods.
    def sync(&) = @mutex.owned? ? yield : @mutex.synchronize(&)

    # Runs the block, calls of this DB in it included, as one transaction:
    # all of it is written, or none (a change and its audit row, Audit).
    def atomically(&)
      later = []
      result = sync do
        outer = @after_commit.nil?
        @after_commit ||= later
        begin
          tx(&)
        ensure
          @after_commit = nil if outer
        end
      end
      later.each(&:call)
      result
    end

    # Runs the block once what is being written is committed, outside the
    # lock (it may take others: Jobs): at once, or within atomically after
    # it ends, and not at all when it fails.
    def after_commit(&block)
      list = @mutex.owned? && @after_commit
      list ? list << block : block.call
    end

    # --- records (see Records) ----------------------------------------------

    # Appends one record at the end of its session. tool_calls: [{id,
    # function: {name, arguments}}]. hidden_from_models: a Hash kept with
    # it that no model is given (Records). A call's result ends its tool's
    # memo (tool_memo), in the same write.
    def add_record(session_id:, role:, content: nil, tool_calls: nil, tool_call_id: nil, name: nil, resumed: false,
                   user_id: nil, speaker_name: nil, hidden_from_models: nil)
      calls = tool_calls && !tool_calls.empty? ? JSON.generate(tool_calls) : nil
      hidden = hidden_from_models
      raise ArgumentError, "hidden_from_models must be a Hash" unless hidden.nil? || hidden.is_a?(Hash)
      hidden = hidden && !hidden.empty? ? JSON.generate(hidden) : nil
      sync do
        id = ID.new
        tx do
          @db.execute(<<~SQL, [id, session_id, role, content, calls, tool_call_id, name, (1 if resumed), user_id, speaker_name, hidden, now])
            INSERT INTO records (id, session_id, role, content, tool_calls, tool_call_id, name, resumed, user_id, speaker_name,
                                 hidden_from_models, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
          if role == "tool" && tool_call_id
            @db.execute("DELETE FROM tool_memos WHERE session_id = ? AND tool_call_id = ?", [session_id, tool_call_id])
          end
        end
        record_row(@db.execute("SELECT * FROM records WHERE id = ?", [id]).first)
      end
    end

    def record(id) = sync { record_row(@db.execute("SELECT * FROM records WHERE id = ?", [id]).first) }

    # What the tool keeps for its call (a Hash), or nil: none, or the call
    # has its result.
    def tool_memo(session_id, tool_call_id)
      sync do
        data = @db.get_first_value("SELECT data FROM tool_memos WHERE session_id = ? AND tool_call_id = ?", [session_id, tool_call_id])
        data && JSON.parse(data)
      end
    end

    # Keeps data (a Hash) for the call, in place of what was kept.
    def set_tool_memo(session_id, tool_call_id, data)
      sync do
        @db.execute(<<~SQL, [session_id, tool_call_id, JSON.generate(data), now])
          INSERT INTO tool_memos (session_id, tool_call_id, data, updated_at) VALUES (?, ?, ?, ?)
          ON CONFLICT (session_id, tool_call_id) DO UPDATE SET data = excluded.data, updated_at = excluded.updated_at
        SQL
      end
    end

    # Records in id order: the latest `limit`, or those after `after`. Of
    # one session, or (chat_only) of the chat's sessions only.
    def records(after: nil, session: nil, chat_only: false, limit: 100)
      conds = []
      params = []
      if session
        conds << "session_id = ?"
        params << session
      end
      conds << CHAT if chat_only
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

    # The newest call of this id in any session (a model's tool call, as
    # open_calls gives it: with record_id, and its record's session_id), or
    # nil: none.
    def tool_call(id)
      r = sync do
        record_row(@db.execute(<<~SQL, [id.to_s]).first)
          SELECT records.* FROM records, json_each(records.tool_calls) AS c
          WHERE records.role = 'assistant' AND records.tool_calls IS NOT NULL AND json_extract(c.value, '$.id') = ?
          ORDER BY records.id DESC LIMIT 1
        SQL
      end
      call = r && r["tool_calls"].find { _1["id"] == id.to_s }
      call&.merge("record_id" => r["id"], "session_id" => r["session_id"])
    end

    # The first record of what the users did (Records.act?) for the call of
    # this id, in any session, or nil: none.
    def act_for(call_id)
      sync do
        record_row(@db.execute(<<~SQL, [call_id.to_s]).first)
          SELECT * FROM records
          WHERE role = 'user' AND COALESCE(content, '') = '' AND json_extract(hidden_from_models, '$.call') = ?
          ORDER BY id LIMIT 1
        SQL
      end
    end

    # Every record of what the users did for the call of this id, oldest
    # first: a call may wait for them more than once (its leave to send,
    # then their choice on what came back).
    def acts_for(call_id)
      sync do
        @db.execute(<<~SQL, [call_id.to_s]).map { record_row(_1) }
          SELECT * FROM records
          WHERE role = 'user' AND COALESCE(content, '') = '' AND json_extract(hidden_from_models, '$.call') = ?
          ORDER BY id
        SQL
      end
    end

    # The chat's calls of the tool `name` made after record `after`, oldest
    # first, each with the id of its record (record_id), as open_calls.
    def chat_calls(name, after:)
      rows = sync do
        @db.execute(<<~SQL, [after.to_s, name.to_s]).map { record_row(_1) }
          SELECT * FROM records
          WHERE #{CHAT} AND role = 'assistant' AND id > ? AND tool_calls IS NOT NULL
            AND EXISTS (SELECT 1 FROM json_each(records.tool_calls) AS c WHERE json_extract(c.value, '$.function.name') = ?)
          ORDER BY id
        SQL
      end
      rows.flat_map do |r|
        r["tool_calls"].select { _1.dig("function", "name") == name }.map { _1.merge("record_id" => r["id"]) }
      end
    end

    # Whether a user message came into the session after record `id` (nil:
    # any).
    def user_record_after?(session_id, id)
      sync { !@db.execute("SELECT 1 FROM records WHERE session_id = ? AND id > ? #{USER} LIMIT 1", [session_id, id.to_s]).empty? }
    end

    # What was said around record `id`: up to `before` records up to it (it
    # included, or not: upto), and up to `after` records after it, in id
    # order. id nil: the latest.
    def said_around(id, before:, after:, upto: true)
      sync do
        bound = id ? "AND id #{upto ? "<=" : "<"} ?" : ""
        earlier = @db.execute("SELECT * FROM records WHERE #{SAID} #{bound} ORDER BY id DESC LIMIT ?", [*id, before]).reverse
        later = id ? @db.execute("SELECT * FROM records WHERE #{SAID} AND id > ? ORDER BY id LIMIT ?", [id, after]) : []
        (earlier + later).map { record_row(_1) }
      end
    end

    # How many user messages there are before the given id (nil: all), and
    # when the oldest of them was written.
    def said_summary(before:)
      sync do
        bound = before ? "AND id < ?" : ""
        r = @db.execute("SELECT COUNT(*) AS n, MIN(created_at) AS oldest FROM records WHERE #{SAID} #{USER} #{bound}", [*before]).first
        { count: r["n"], oldest_at: r["oldest"] }
      end
    end

    # The record of what was said whose id is this one or ends with these
    # digits (ID.parse: a model's), or [] none, or more than one.
    def said_named(given) = sync { @db.execute("SELECT * FROM records WHERE #{SAID} AND #{NAMED}", [given, given]).map { record_row(_1) } }

    # What was said (both sides) before `before` (nil: any), matching any of
    # the terms. Records matching more terms come first, then newer ones.
    def search_records(terms, before:, limit:)
      return [] if terms.empty?
      conds = []
      params = []
      terms.each do |t|
        if t.length >= 3
          conds << "(r.rowid IN (SELECT rowid FROM records_fts WHERE records_fts MATCH ?))"
          params << %("#{t.gsub('"', '""')}")
        else
          conds << "(r.content LIKE ? ESCAPE '\\')"
          params << "%#{t.gsub(/[\\%_]/) { "\\#{_1}" }}%"
        end
      end
      sync do
        @db.execute(<<~SQL, [*params, *before, limit]).map { record_row(_1.except("score")) }
          SELECT * FROM (
            SELECT r.*, (#{conds.join(" + ")}) AS score FROM records r
            WHERE #{SAID} #{"AND r.id < ?" if before}
          ) WHERE score > 0
          ORDER BY score DESC, id DESC LIMIT ?
        SQL
      end
    end

    # --- events (see Chats) ---------------------------------------------------

    # tool_call_id: the call that posts it, when a tool does.
    def add_event(kind, body, tool_call_id: nil)
      sync do
        id = ID.new
        @db.execute("INSERT INTO events (id, kind, body, created_at, tool_call_id) VALUES (?, ?, ?, ?, ?)",
                    [id, kind, JSON.generate(body), now, tool_call_id])
        event_row(@db.execute("SELECT * FROM events WHERE id = ?", [id]).first)
      end
    end

    # The events the call posted, oldest first.
    def events_of_call(tool_call_id)
      sync { @db.execute("SELECT * FROM events WHERE tool_call_id = ? ORDER BY id", [tool_call_id]).map { event_row(_1) } }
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

    # --- inferences ---------------------------------------------------------

    def add_inference(llm:, started_at:, session: nil, stage: nil, duration_ms: nil, input_tokens: nil, output_tokens: nil,
                      generation_ms: nil, tokens_per_second: nil, model: nil, cached_tokens: nil, cost_usd: nil)
      values = [ID.new, session, stage, llm, started_at, duration_ms, input_tokens, output_tokens, generation_ms, tokens_per_second,
                model, cached_tokens, cost_usd]
      sync do
        @db.execute(<<~SQL, values)
          INSERT INTO inferences (id, session_id, stage, llm, started_at, duration_ms, input_tokens, output_tokens, generation_ms,
                                  tokens_per_second, model, cached_tokens, cost_usd)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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

    # The endpoint (llms' name) of the session's last inference at this
    # stage, or nil.
    def last_llm(session, stage:)
      sync { @db.get_first_value("SELECT llm FROM inferences WHERE session_id = ? AND stage = ? ORDER BY id DESC LIMIT 1", [session, stage]) }
    end

    # Every inference, or a session's, in id order.
    def inferences(session: nil)
      sync do
        rows = session ? @db.execute("SELECT * FROM inferences WHERE session_id = ? ORDER BY id", [session]) : @db.execute("SELECT * FROM inferences ORDER BY id")
        rows.map { row(_1) }
      end
    end

    # --- logs ---------------------------------------------------------------

    def add_log(level:, text:, session: nil)
      sync do
        id = ID.new
        @db.execute("INSERT INTO logs (id, created_at, level, session_id, text) VALUES (?, ?, ?, ?, ?)", [id, now, level, session, text])
        row(@db.execute("SELECT * FROM logs WHERE id = ?", [id]).first)
      end
    end

    # Newest first. session: that session's lines only. before / after:
    # lines with a smaller / greater id (paging back, catching up).
    def logs(session: nil, before: nil, after: nil, limit: 200)
      conds = []
      params = []
      if session
        conds << "session_id = ?"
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
    def prune_logs(before:) = sync { @db.execute("DELETE FROM logs WHERE created_at < ?", [before]) }

    # --- sessions (see Sessions) ------------------------------------------
    # A session is only an id that records, log lines and inferences carry.
    # A task's is the task's (tasks.session_id); any other is the chat's. What
    # there is to know of one is in its records.

    # A new session's id: as every id, after every one given before.
    def new_session = ID.new

    # The newest chat session that has records, or nil.
    def latest_chat_session
      sync { @db.get_first_value("SELECT MAX(session_id) FROM records WHERE session_id NOT IN (#{TASK_SESSIONS})") }
    end

    # Whether the session is the chat's (no task's), and has records.
    def chat_session?(id)
      sync { !@db.execute("SELECT 1 FROM records WHERE session_id = ? AND session_id NOT IN (#{TASK_SESSIONS}) LIMIT 1", [id]).empty? }
    end

    # When the session started: its first record (nil: none yet).
    def session_started_at(id) = sync { started_at(id) }

    # The chat session just before this one: {id, started_at}, or nil.
    def previous_chat_session(id) = sync { previous_chat(id) }

    # The chat session this one continues, or nil: the one before it, once
    # it was joined to it (join_previous_session): the audit says so
    # (session_joined, Sessions#join_previous).
    def session_continues(id)
      sync { joined?(id) ? previous_chat(id)&.fetch("id") : nil }
    end

    # Whether a chat session continues this one: the chat session after it
    # was joined to it.
    def continued?(id)
      sync do
        nxt = @db.get_first_value("SELECT MIN(session_id) FROM records WHERE session_id > ? AND session_id NOT IN (#{TASK_SESSIONS})", [id])
        nxt ? joined?(nxt) : false
      end
    end

    # Each session among `ids` that is a task's or has records, newest
    # first: when it started and last changed (its records; a task's also
    # when it was made and ended), and its task (nil: the chat's).
    def session_summaries(ids)
      ids = ids.compact.uniq
      return [] if ids.empty?
      sync do
        ids.sort.reverse.filter_map do |id|
          r = @db.execute("SELECT MIN(created_at) AS first, MAX(created_at) AS last FROM records WHERE session_id = ?", [id]).first
          task = task_row(@db.execute("SELECT * FROM tasks WHERE session_id = ?", [id]).first)
          next unless task || r["first"]
          { "id" => id, "task" => task,
            "started_at" => task ? task["created_at"] : r["first"],
            "ended_at" => [r["last"], task&.dig("finished_at")].compact.max || task&.dig("created_at") }
        end
      end
    end

    # The session the task was asked in (nil: none).
    def task_origin_session(task_id) = sync { @db.get_first_value("SELECT origin_session FROM tasks WHERE id = ?", [task_id]) }

    # --- tasks --------------------------------------------------------------
    # A task moves on through Tasks; see there.

    # A task, with its own session, queued (a job: Jobs). Its input is
    # given when it starts (Worker); its Mindset is chosen then. attribute:
    # what it holds to begin with (Flow); set as it is, without an audit row
    # (Tasks.change_attribute moves it on). origin_session / origin_call: where
    # it was asked for. url_sources: {url => message id}, where each URL of
    # the task was pasted. Returns the task.
    def add_task(content:, attribute: Flow::NOTHING, origin_session: nil, origin_call: nil, reply_to: nil, url_sources: nil)
      sources = url_sources && !url_sources.empty? ? JSON.generate(url_sources) : nil
      task = sync do
        id = ID.new
        values = [id, JSON.generate(content), new_session, origin_session, origin_call, reply_to, sources,
                  JSON.generate(Flow.state(attribute).map(&:to_s)), now]
        @db.execute(<<~SQL, values)
          INSERT INTO tasks (id, content, session_id, origin_session, origin_call, reply_to, url_sources, attribute, status, created_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'queued', ?)
        SQL
        task_row(@db.execute("SELECT * FROM tasks WHERE id = ?", [id]).first)
      end
      after_commit { jobs.wake(task["session_id"]) }
      task
    end

    def task(id) = sync { task_row(@db.execute("SELECT * FROM tasks WHERE id = ?", [id]).first) }

    # The tasks whose id is this one or ends with these digits (ID.parse: a
    # model's): one, none, or more than one.
    def tasks_named(given) = sync { @db.execute("SELECT * FROM tasks WHERE #{NAMED}", [given, given]).map { task_row(_1) } }

    # The task whose session this is, or nil (the chat's).
    def task_of_session(session) = sync { task_row(@db.execute("SELECT * FROM tasks WHERE session_id = ?", [session]).first) }

    # Running from now on; started_at stays the first start.
    def start_task(id)
      sync { @db.execute("UPDATE tasks SET status = 'running', started_at = COALESCE(started_at, ?) WHERE id = ?", [now, id]) }
    end

    def set_task_mindset(id, name) = sync { @db.execute("UPDATE tasks SET mindset = ? WHERE id = ?", [name, id]) }

    # What the task may open on the Web from now on (tools/web.rb).
    def set_task_state(id, state) = sync { @db.execute("UPDATE tasks SET state = ? WHERE id = ?", [JSON.generate(state), id]) }

    # The states the task is in (Flow), as symbols.
    def task_attribute(id)
      sync do
        text = @db.get_first_value("SELECT attribute FROM tasks WHERE id = ?", [id])
        Flow.state(text ? JSON.parse(text).map(&:to_sym) : [])
      end
    end

    # Only through Tasks.change_attribute, which audits the change.
    def set_task_attribute(id, attr)
      sync { @db.execute("UPDATE tasks SET attribute = ? WHERE id = ?", [JSON.generate(attr.map(&:to_s)), id]) }
    end

    # How many tasks were asked for in the session since `since` (an
    # ISO8601 time: when the input it is answering came).
    def tasks_since(session, since)
      sync { @db.get_first_value("SELECT COUNT(*) FROM tasks WHERE origin_session = ? AND created_at >= ?", [session, since]) }
    end

    # Ends the task (done / failed). What it may open on the Web is only
    # for going on: it is not kept. Nor is what its tools kept for calls
    # left without a result (tool_memos): no one answers them now.
    def end_task(task_id, status:, error: nil)
      sync do
        tx do
          @db.execute("UPDATE tasks SET status = ?, error = ?, finished_at = ?, state = NULL WHERE id = ?", [status, error, now, task_id])
          @db.execute("DELETE FROM tool_memos WHERE session_id = (SELECT session_id FROM tasks WHERE id = ?)", [task_id])
        end
      end
    end

    ACTIVE_TASK = %w[queued running].freeze
    ENDED_TASK = %w[done failed].freeze

    # Tasks not ended yet, oldest first.
    def active_tasks(limit: 10)
      sync { @db.execute("SELECT * FROM tasks WHERE status IN (#{quoted(ACTIVE_TASK)}) ORDER BY id LIMIT ?", [limit]).map { task_row(_1) } }
    end

    # Every task not ended yet (to queue again, or to give a result to), oldest first.
    def open_tasks = sync { @db.execute("SELECT * FROM tasks WHERE status IN (#{quoted(ACTIVE_TASK)}) ORDER BY id").map { task_row(_1) } }

    # Tasks that ended since `since`, newest first.
    def ended_tasks(since:, limit: 5)
      sync do
        @db.execute(<<~SQL, [since, limit]).map { task_row(_1) }
          SELECT * FROM tasks WHERE status IN (#{quoted(ENDED_TASK)}) AND COALESCE(finished_at, created_at) >= ?
          ORDER BY id DESC LIMIT ?
        SQL
      end
    end

    # How many tasks failed since `since`.
    def failed_tasks_count(since:)
      sync { @db.get_first_value("SELECT COUNT(*) FROM tasks WHERE status = 'failed' AND COALESCE(finished_at, created_at) >= ?", [since]) }
    end

    # Every task, newest first (for the app's task list).
    def tasks(limit: 100)
      sync { @db.execute("SELECT * FROM tasks ORDER BY id DESC LIMIT ?", [limit]).map { task_row(_1) } }
    end

    # The latest tasks, newest first, each with what the inferences of its
    # session add up to.
    def recent_tasks(limit: 10)
      sync do
        @db.execute(<<~SQL, [limit]).map { task_row(_1).except("state") }
          SELECT t.*, COALESCE(x.n, 0) AS inferences, x.input_tokens, x.output_tokens, x.generation_ms
          FROM tasks t LEFT JOIN (
            SELECT session_id, COUNT(*) AS n, SUM(input_tokens) AS input_tokens, SUM(output_tokens) AS output_tokens,
                   SUM(generation_ms) AS generation_ms
            FROM inferences GROUP BY session_id
          ) x ON x.session_id = t.session_id
          ORDER BY t.id DESC LIMIT ?
        SQL
      end
    end

    # --- secrets (see Secrets) --------------------------------------------

    # With the name of who set it (set_by_name; nil: no such user).
    def secret(name) = sync { row(@db.execute("#{SECRET} WHERE s.name = ?", [name]).first) }

    def secrets = sync { @db.execute("#{SECRET} ORDER BY s.name").map { row(_1) } }

    # The value for name, in place of the one there was. set_by: users.id.
    def put_secret(name, spec:, sealed:, set_by:, expires_at: nil)
      sync do
        @db.execute(<<~SQL, [name, spec, sealed, set_by, now, expires_at])
          INSERT INTO secrets (name, spec, sealed, set_by, set_at, expires_at) VALUES (?, ?, ?, ?, ?, ?)
          ON CONFLICT(name) DO UPDATE SET spec = excluded.spec, sealed = excluded.sealed, set_by = excluded.set_by,
            set_at = excluded.set_at, expires_at = excluded.expires_at, last_used_at = NULL
        SQL
      end
    end

    # False when there was none.
    def delete_secret(name)
      sync do
        @db.execute("DELETE FROM secrets WHERE name = ?", [name])
        @db.changes == 1
      end
    end

    def touch_secret(name) = sync { @db.execute("UPDATE secrets SET last_used_at = ? WHERE name = ?", [now, name]) }

    # --- the audit (see Audit) ------------------------------------------

    # Appends one row; there is nothing to change or delete one.
    def add_audit(kind:, detail:, session: nil, task_id: nil, tool_call_id: nil)
      sync do
        id = ID.new
        @db.execute("INSERT INTO audit (id, created_at, kind, session_id, task_id, tool_call_id, detail) VALUES (?, ?, ?, ?, ?, ?, ?)",
                    [id, now, kind, session, task_id, tool_call_id, JSON.generate(detail)])
        id
      end
    end

    # Audit rows in id order: of one kind (or all), of one session (or
    # any), those after `after` (nil: from the first).
    def audit(kind: nil, session: nil, after: nil, limit: 1000)
      conds = ["id > ?"]
      params = [after.to_s]
      if kind
        conds << "kind = ?"
        params << kind
      end
      if session
        conds << "session_id = ?"
        params << session
      end
      sync do
        @db.execute("SELECT * FROM audit WHERE #{conds.join(" AND ")} ORDER BY id LIMIT ?", [*params, limit])
           .map { |h| row(h).merge("detail" => JSON.parse(h["detail"])) }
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
        @db.execute("INSERT INTO invites (id, code_hash, created_by, for_user, created_at, expires_at) VALUES (?, ?, ?, ?, ?, ?)",
                    [ID.new, code_hash, created_by, for_user, now, expires_at])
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
          @db.execute("INSERT INTO passkeys (id, user_id, credential_id, public_key, sign_count, created_at) VALUES (?, ?, ?, ?, ?, ?)",
                      [ID.new, user_id, credential_id, public_key, sign_count, t])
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
        user_id = ID.new
        tx do
          t = now
          @db.execute("UPDATE invites SET used_at = ? WHERE id = ? AND used_at IS NULL", [t, invite_id])
          raise SQLite3::ConstraintException, "invite used" unless @db.changes == 1
          @db.execute("INSERT INTO users (id, name, webauthn_id, created_at) VALUES (?, ?, ?, ?)", [user_id, name, webauthn_id, t])
          @db.execute("UPDATE invites SET used_by = ? WHERE id = ?", [user_id, invite_id])
          @db.execute("INSERT INTO passkeys (id, user_id, credential_id, public_key, sign_count, created_at) VALUES (?, ?, ?, ?, ?, ?)",
                      [ID.new, user_id, credential_id, public_key, sign_count, t])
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
        @db.execute("INSERT INTO auth_tokens (id, user_id, token_hash, device, created_at, last_used_at) VALUES (?, ?, ?, ?, ?, ?)",
                    [ID.new, user_id, token_hash, device, t, t])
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

    # The tasks' sessions. Any other session is the chat's.
    TASK_SESSIONS = "SELECT session_id FROM tasks WHERE session_id IS NOT NULL"
    # A record of the chat.
    CHAT = "session_id NOT IN (#{TASK_SESSIONS})"
    # What was said: in the chat, a user message (user) or what Mio said
    # (assistant), with content. Any other record is not part of the
    # conversation (a tool call with nothing said, a result, a task's).
    SAID = "(#{CHAT} AND role IN ('user', 'assistant') AND COALESCE(content, '') != '')"
    # User messages only: the chat's user records.
    USER = "AND #{CHAT} AND role = 'user'"
    # A row named by a model's id (ID.parse), given twice: the id, or the
    # digits it ends with.
    NAMED = "(id = ? OR substr(id, -#{ID::SHORT}) = ?)"
    # A secret's row, with the name of who set it.
    SECRET = "SELECT s.*, u.name AS set_by_name FROM secrets s LEFT JOIN users u ON u.id = s.set_by"
    # Where ids are given (ID.past is told the latest of each at open).
    ID_TABLES = %w[records events inferences logs tasks audit users passkeys auth_tokens invites].freeze
    private_constant :TASK_SESSIONS, :CHAT, :SAID, :USER, :NAMED, :SECRET, :ID_TABLES

    # The latest id of each table, and of the sessions.
    def held_ids
      sync do
        ID_TABLES.map { @db.get_first_value("SELECT MAX(id) FROM #{_1}") } + [@db.get_first_value("SELECT MAX(session_id) FROM records")]
      end.compact
    end

    def quoted(list) = list.map { "'#{_1}'" }.join(", ")

    # A transaction, or within atomically's, a part of it. => the block's
    # value (SQLite3's transaction gives true).
    def tx
      return yield if @db.transaction_active?
      result = nil
      @db.transaction { result = yield }
      result
    end

    # Call inside sync.
    def started_at(id) = @db.get_first_value("SELECT MIN(created_at) FROM records WHERE session_id = ?", [id])

    def previous_chat(id)
      prev = @db.get_first_value("SELECT MAX(session_id) FROM records WHERE session_id < ? AND #{CHAT}", [id])
      prev && { "id" => prev, "started_at" => started_at(prev) }
    end

    # Whether the chat session was joined to the one before (the audit's
    # session_joined).
    def joined?(id) = !@db.execute("SELECT 1 FROM audit WHERE session_id = ? AND kind = 'session_joined' LIMIT 1", [id]).empty?

    def task_row(h)
      r = row(h)
      return nil unless r
      %w[content url_sources attribute state].each { r[_1] = r[_1] && JSON.parse(r[_1]) }
      r
    end

    def row(h) = h && h.select { |k, _| k.is_a?(String) }

    def record_row(h)
      r = row(h)
      return nil unless r
      r["tool_calls"] = r["tool_calls"] && JSON.parse(r["tool_calls"])
      r["hidden_from_models"] = r["hidden_from_models"] && JSON.parse(r["hidden_from_models"])
      r
    end

    def event_row(h)
      r = row(h)
      r && r.merge("body" => JSON.parse(r["body"]))
    end
  end
end
