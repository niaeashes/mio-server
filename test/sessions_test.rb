require_relative "test_helper"
require "stringio"

class SessionsTest < Minitest::Test
  include TestHelpers

  def setup
    @db = Mio::DB.new(":memory:")
    @sessions = Mio::Sessions.new(db: @db, gap_minutes: 60)
    @hub = Mio::Hub.new
    @chats = Mio::Chats.new(db: @db, sessions: @sessions, hub: @hub)
    @log = Mio::Logs::Recorder.new(Logger.new(StringIO.new), db: @db, keep_days: 14)
    @tools = Mio::Tools.new(db: @db, sessions: @sessions)
  end

  def raw = @db.instance_variable_get(:@db)

  # Moves everything said so far back in time.
  def hours_pass(hours)
    back = ->(iso) { (Time.iso8601(iso) - hours * 3600).iso8601(3) }
    raw.execute("SELECT id, created_at FROM records").each { raw.execute("UPDATE records SET created_at = ? WHERE id = ?", [back.(_1["created_at"]), _1["id"]]) }
  end

  def worker(*answers)
    @llm = FakeLLM.new(*answers)
    factory = lambda do |on_status, on_record|
      Mio::Agent.new(db: @db, llm: @llm, tools: @tools, persona: persona, config: default_config, logger: @log, sessions: @sessions,
                     on_status: on_status, on_record: on_record)
    end
    Mio::Worker.new(db: @db, agent_factory: factory, hub: @hub, logger: @log, chats: @chats)
  end

  # Runs the inside's next queued job, as the worker's thread does; the fake
  # model it used.
  def run_next(*answers)
    w = worker(*answers)
    job = @db.jobs.claim or flunk("nothing queued")
    w.send(:run, job)
    @llm
  end

  def test_a_chat_lives_on_and_is_cut_by_time
    first = say(@chats, "Good morning")
    session = @chats.current
    assert_equal first["session_id"], session
    assert_equal %w[queued chat high], @db.jobs.get(session).values_at("status", "kind", "priority")
    assert @db.chat_session?(session)
    run_next(answer("Morning!"))
    assert_nil @db.jobs.get(session) # it waits: no job, the thread is let go
    assert_equal "waiting", @chats.state["state"]

    second = say(@chats, "Sunny today?") # same chat, queued again
    assert_equal [session, session, "queued"], [second["session_id"], @chats.current, @db.jobs.status(session)]
    run_next(answer("Yes!"))

    hours_pass(3) # its life is over: a new chat
    assert_nil @chats.current
    third = say(@chats, "I'm home")
    refute_equal first["session_id"], third["session_id"]
    assert_equal session, @db.previous_chat_session(third["session_id"])["id"]

    # A task's session is its own, under the session it was asked in; it is not the chat's.
    task = @db.add_task(content: { "question" => "Check this" }, origin_session: third["session_id"])
    refute_includes [session, third["session_id"]], task["session"]
    assert_equal third["session_id"], @sessions.parent(task)
    assert_equal %w[task middle], @db.jobs.get(task["session"]).values_at("kind", "priority")
    @db.add_record(session_id: task["session"], role: "user", content: "Check this")
    refute @db.chat_session?(task["session"])
    assert_equal third["session_id"], @db.latest_chat_session
  end

  # Events neither keep a chat alive nor wait for one: they make one.
  def test_an_event_goes_to_the_chat_alive_or_a_new_one
    say(@chats, "Hi")
    run_next(answer("Hello"))
    hours_pass(2)
    @chats.post_event("task_finished", { "task" => 1, "status" => "done" })
    chat = @chats.current
    assert_equal "queued", @db.jobs.status(chat)
    assert_empty @db.session_records([chat]) # begun, nothing in it yet
    llm = run_next(answer("Your task is done."))
    assert_equal %w[assistant tool], @db.session_records([chat]).first(2).map { _1["role"] }
    assert_includes llm.requests.first[:messages].last["content"], "task_finished"
    hours_pass(2)
    assert_nil @chats.current # the answer to an event counted, but no longer
  end

  def test_a_failed_chat_waits_for_input_and_tells_by_its_state
    statuses = []
    @hub.define_singleton_method(:publish) { |ev, data| statuses << data if ev == "status" }
    say(@chats, "Hi")
    run_next # no answer: the model fails
    session = @chats.current
    assert_equal "failed", @db.jobs.status(session)
    assert_equal "failed", statuses.last.dig("chat", "state")
    assert_equal %w[user], @db.session_records([session]).map { _1["role"] } # nothing recorded for it
    say(@chats, "Are you there?")
    llm = run_next(answer("Sorry, yes!"))
    # The message it did not answer is sent with the new one.
    assert_equal ["Hi", "Are you there?"], llm.requests.first[:messages].drop(1).map { _1["content"].lines.last }
    assert_nil @db.jobs.status(session)
    assert_equal({ "session" => session, "state" => "waiting", "through" => @db.last_record(session)["id"] }, statuses.last["chat"])
  end

  # A message that came while a run failed is new input: tried once more.
  # The one it failed on is not (it would fail on and on).
  def test_a_failed_run_retries_only_for_what_came_during_it
    say(@chats, "Hi")
    @llm = nil
    w = worker
    @llm.define_singleton_method(:chat) { |**| say_later.call; raise "timeout" }
    late = -> { say(@chats, "Hello?") }
    @llm.define_singleton_method(:say_later) { late }
    job = @db.jobs.claim
    w.send(:run, job)
    assert_equal "queued", @db.jobs.status(job["session"])
    @llm.define_singleton_method(:chat) { |**| raise "timeout" }
    w.send(:run, @db.jobs.claim)
    assert_equal "failed", @db.jobs.status(job["session"]) # nothing new came: it stays failed
  end

  # Resting is decided with what the records say then: input that is there
  # is never left waiting.
  def test_a_chat_with_input_left_does_not_rest
    w = worker
    say(@chats, "Hi")
    job = @db.jobs.claim
    w.send(:rest, job)
    assert_equal "queued", @db.jobs.status(job["session"]) # its session ends with a message
    job = @db.jobs.claim
    mio_said(@db, @db.last_record(job["session"]), "Hello")
    @db.add_event("task_finished", { "task" => 1 })
    w.send(:rest, job)
    assert_equal "queued", @db.jobs.status(job["session"]) # an event waits
    job = @db.jobs.claim
    @db.take_events(job["session"])
    w.send(:rest, job)
    assert_nil @db.jobs.get(job["session"]) # it waits
    assert_nil @db.jobs.rest(job["session"]) { true } # not running
  end

  # Input that nobody would answer: after a crash between writing it and
  # waking the chat, and events left when a chat ended.
  def test_nudge_gets_stranded_input_answered
    say(@chats, "Hi")
    job = @db.jobs.claim
    @db.jobs.rest(job["session"]) { false } # as if it rested before the message was written
    assert_nil @db.jobs.get(job["session"])
    assert @chats.nudge
    assert_equal "queued", @db.jobs.status(job["session"])
    refute @chats.nudge # nothing more to do

    @db.jobs.claim
    mio_said(@db, @db.last_record(job["session"]), "Hello")
    @db.jobs.rest(job["session"]) { false }
    hours_pass(2)
    @db.add_event("task_finished", { "task" => 1 }) # no chat alive to take it
    assert @chats.nudge
    refute_equal job["session"], @chats.current
    assert_equal "queued", @db.jobs.status(@chats.current)
  end

  # After a restart (the jobs were in memory), the queue is made again from
  # the tasks and the records: what has input left runs, what waits for the
  # users does not.
  def test_a_restart_queues_again_what_has_input_left
    say(@chats, "Hi") # the chat, cut off before it answered
    asked = @db.add_task(content: { "question" => "Asks the users" })
    @db.start_task(asked["id"])
    @db.add_record(session_id: asked["session"], role: "user", content: "x")
    @db.add_record(session_id: asked["session"], role: "assistant", content: "",
                   tool_calls: [{ "id" => "q", "function" => { "name" => "ask_user", "arguments" => { "question" => "?" } } }])
    queued = @db.add_task(content: { "question" => "Not started" })
    done = @db.add_task(content: { "question" => "Done" })
    @db.end_task(done["id"], status: "done")

    @db.instance_variable_set(:@jobs, nil) # a new process: no jobs
    hours_pass(3) # even when the chat's life is over by then
    Mio::Workers.new([], db: @db, hub: @hub, chats: @chats).start
    assert_equal [@db.latest_chat_session, queued["session"]].sort,
                 [@db.jobs.get(@db.latest_chat_session), @db.jobs.get(queued["session"])].map { _1["session"] }.sort
    assert_nil @db.jobs.get(asked["session"]) # it waits for the users
    assert_nil @db.jobs.get(done["session"])
    assert_equal({ "running" => 0, "queued" => 2 }, @db.jobs.counts)
  end

  # A DB from when jobs were kept: what the tasks and inferences need is
  # carried over from the jobs once, and what had not ended goes on.
  def test_an_older_db_is_carried_over
    Dir.mktmpdir do |dir|
      path = File.join(dir, "mio.db")
      old = SQLite3::Database.new(path)
      old.execute_batch(<<~SQL)
        CREATE TABLE records (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id INTEGER NOT NULL, seq INTEGER NOT NULL, role TEXT NOT NULL,
          content TEXT, tool_calls TEXT, tool_call_id TEXT, name TEXT, speaker TEXT, speaker_name TEXT, user_id INTEGER, job_id INTEGER,
          created_at TEXT NOT NULL, UNIQUE (session_id, seq));
        CREATE TABLE jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, message_id INTEGER NOT NULL, mindset TEXT NOT NULL, input TEXT,
          priority TEXT NOT NULL DEFAULT 'middle', tell TEXT NOT NULL DEFAULT 'tell', reply_to INTEGER, status TEXT NOT NULL, state TEXT,
          payload TEXT, session INTEGER, continues INTEGER, window_start INTEGER, error TEXT, created_at TEXT NOT NULL, started_at TEXT,
          finished_at TEXT);
        CREATE TABLE inferences (id INTEGER PRIMARY KEY AUTOINCREMENT, job_id INTEGER, stage TEXT, llm TEXT NOT NULL, started_at TEXT NOT NULL,
          duration_ms INTEGER, input_tokens INTEGER, output_tokens INTEGER, generation_ms INTEGER, tokens_per_second REAL, model TEXT,
          cached_tokens INTEGER, cost_usd REAL);
        CREATE TABLE logs (id INTEGER PRIMARY KEY AUTOINCREMENT, at TEXT NOT NULL, level TEXT NOT NULL, job_id INTEGER, session INTEGER,
          text TEXT NOT NULL);
        CREATE TABLE tasks (id INTEGER PRIMARY KEY AUTOINCREMENT, content TEXT NOT NULL, origin_job_id INTEGER, reply_to INTEGER,
          url_sources TEXT, status TEXT NOT NULL, document TEXT, mindset TEXT, history TEXT, error TEXT, created_at TEXT NOT NULL,
          finished_at TEXT);
        CREATE TABLE credential_uses (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, toolset TEXT NOT NULL, tool TEXT NOT NULL,
          origin TEXT NOT NULL, job_id INTEGER, at TEXT NOT NULL);
        CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
        INSERT INTO meta VALUES ('last_session', '9');
        -- The chat (job 1, session 3), and tasks 1 (running in session 5, by job 2) and 2 (queued, job 3 never started).
        INSERT INTO jobs (id, message_id, mindset, status, session, created_at) VALUES (1, 0, 'chat', 'waiting', 3, '2026-12-01T10:00:00.000+09:00');
        INSERT INTO jobs (id, message_id, mindset, status, session, payload, state, created_at, started_at)
          VALUES (2, 0, 'web-reading', 'running', 5, '{"task_id":1}', '{"allowed":["https://a.example/"]}', 'x', '2026-12-01T10:01:00.000+09:00');
        INSERT INTO jobs (id, message_id, mindset, status, payload, input, created_at) VALUES (3, 0, '', 'queued', '{"task_id":2}', 'in', 'x');
        INSERT INTO tasks (id, content, origin_job_id, status, mindset, history, created_at)
          VALUES (1, '{"question":"a"}', 1, 'running', 'web-reading', '[]', '2026-12-01T10:00:30.000+09:00');
        INSERT INTO tasks (id, content, origin_job_id, status, history, created_at) VALUES (2, '{"question":"b"}', 1, 'queued', '[]', 'x');
        INSERT INTO records (session_id, seq, role, content, job_id, created_at) VALUES (3, 1, 'user', 'Look it up', NULL, '2026-12-01T10:00:00.000+09:00');
        INSERT INTO records (session_id, seq, role, content, job_id, created_at) VALUES (5, 1, 'user', 'a', 2, '2026-12-01T10:01:00.000+09:00');
        INSERT INTO inferences (job_id, llm, started_at) VALUES (2, 'local', 'x');
        INSERT INTO credential_uses (name, toolset, tool, origin, job_id, at) VALUES ('tavily', 'tavily', 'search', 'o', 2, 'x');
      SQL
      old.close

      db = Mio::DB.new(path)
      a, b = db.task(1), db.task(2)
      assert_equal [5, 3, "2026-12-01T10:01:00.000+09:00", { "allowed" => ["https://a.example/"] }],
                   a.values_at("session", "origin_session", "started_at", "state")
      assert_equal [10, 3], b.values_at("session", "origin_session") # given one past every one given out before
      assert_equal [5], db.inferences.map { _1["session"] }
      assert_equal 11, db.new_session
      assert_equal 3, db.latest_chat_session # the tasks' sessions are not the chat's
      assert_equal %w[Look\ it\ up], db.records(chat_only: true).map { _1["content"] }

      # What had not ended goes on: both tasks, and the chat's message left unanswered.
      chats = Mio::Chats.new(db: db, sessions: Mio::Sessions.new(db: db))
      Mio::Workers.new([], db: db, hub: Mio::Hub.new, chats: chats).start
      assert_equal [3, 5, 10], [3, 5, 10].select { db.jobs.status(_1) == "queued" }
      assert_equal 1, Mio::DB.new(path).task(1)["id"] # opened again: nothing more to carry over
    end
  end

  # A session joined that was cut off in a tool call is closed too, or every
  # request would carry a call with no result.
  def test_a_call_cut_off_in_the_session_joined_is_closed
    first = say(@chats, "Look something up")
    @db.add_record(session_id: first["session_id"], role: "assistant", content: "",
                   tool_calls: [{ "id" => "c1", "function" => { "name" => "status", "arguments" => {} } }])
    @db.jobs.finish(first["session_id"])
    hours_pass(3)
    say(@chats, "About earlier")
    llm = run_next(tool_call("join_previous_session", {}), answer("Right."))
    sent = llm.requests.last[:messages]
    call = sent.index { _1["tool_calls"]&.first&.dig("id") == "c1" }
    assert_equal ["tool", "c1", Mio::Agent::CUT_CALL], sent[call + 1].values_at("role", "tool_call_id", "content")
    assert_equal Mio::Agent::CUT_CALL, @db.last_record(first["session_id"])["content"] # recorded where it was cut
  end

  # The limit of tasks is per reply: a long-lived chat answers many.
  def test_the_task_limit_is_per_input
    task_desk = Object.new
    db = @db
    task_desk.define_singleton_method(:create) do |content, **kw|
      db.add_task(content: content, **kw.slice(:origin_session, :origin_call))
    end
    task_desk.define_singleton_method(:outlook) { nil }
    @tools = Mio::Tools.new(db: @db, sessions: @sessions, task_desk: task_desk)
    say(@chats, "Look up three things")
    run_next(tool_call("status", {}), *Array.new(3) { tool_call("start_task", { "question" => "q" }) },
             tool_call("start_task", { "question" => "q4" }), answer("Three."))
    assert_equal 3, @db.tasks.size
    assert_includes @db.records.select { _1["role"] == "tool" }.last["content"], "at most 3"
    # Each knows the session and the call it was asked in.
    calls = @db.records.flat_map { Array(_1["tool_calls"]) }.select { _1.dig("function", "name") == "start_task" }.map { _1["id"] }
    assert_equal [[@chats.current, calls[0]]], @db.tasks.last(1).map { _1.values_at("origin_session", "origin_call") }
    sleep 0.002 # the next input comes later
    @chats.post_event("task_finished", { "task" => 1 })
    w = worker(tool_call("status", {}), tool_call("start_task", { "question" => "follow-up" }), answer("And one more."))
    w.send(:run, @db.jobs.claim(priorities: %w[high]))
    assert_equal 4, @db.tasks.size
  end

  def test_a_new_chat_sees_only_itself_and_hears_of_the_one_before
    exchange(@db, @chats, "Let's have curry for dinner", "Sounds good")
    hours_pass(3)
    say(@chats, "I'm home")
    llm = run_next(answer("Welcome back!"))
    sent = llm.requests.first[:messages]
    assert_equal %w[system user], sent.map { _1["role"] } # nothing of the earlier session
    latest = sent.last["content"]
    assert_includes latest, "A new session starts here"
    assert_includes latest, "\"Let's have curry for dinner\" -> \"Sounds good\""
    assert_includes latest, "up to 3h before"
    assert_includes latest, "join_previous_session"
    assert_includes latest, "I'm home"
  end

  def test_joining_the_previous_session_shows_it_from_then_on
    first = exchange(@db, @chats, "Let's have curry for dinner", "Sounds good")
    s1 = first["session_id"]
    hours_pass(3)
    say(@chats, "Actually, forget what I said earlier")
    s2 = @chats.current
    llm = run_next(tool_call("join_previous_session", {}), answer("No curry, then!"))
    assert_equal s1, @db.session_continues(s2)

    # After the tool, the request carries the earlier session's records first; the note is gone.
    before, after = llm.requests[0][:messages], llm.requests[1][:messages]
    refute(before.any? { _1["content"].end_with?("Let's have curry for dinner") })
    assert_equal ["Let's have curry for dinner", "Sounds good"], after[1, 2].map { _1["content"].lines.last }
    refute(after.any? { _1["content"].include?("A new session starts here") })
    assert_includes after.last["content"], "Joined the previous session"

    # Nothing moved: each record stays in its session.
    assert_equal [s1, s1], @db.session_records([s1]).map { _1["session_id"] }
    assert_equal [s1, s2], @sessions.chain(s2)

    # The next message continues there; it cannot be joined again.
    say(@chats, "So what shall we have?")
    assert_equal s2, @chats.current
    assert_nil @sessions.joinable_previous(s2)
  end

  def test_who_may_join
    exchange(@db, @chats, "Earlier topic", "Yeah")
    hours_pass(3)
    say(@chats, "New topic")
    s2 = @chats.current
    s1 = @db.previous_chat_session(s2)["id"]
    assert_nil @sessions.joinable_previous(s1) # nothing before the first
    refute_includes @tools.call("join_previous_session", {}, { message_id: 0, session: s2 }), "Joined the previous session"
    assert(@tools.definitions("chat").any? { _1.dig(:function, :name) == "join_previous_session" })
    assert_nil @db.session_continues(s2)
    joined = @tools.call("join_previous_session", {}, { session: s2 })
    assert joined.start_with?(Mio::Sessions::JOINED)
    assert_nil @db.session_continues(s2) # joined once its result is recorded, as the Agent does
    @db.add_record(session_id: s2, role: "tool", tool_call_id: "j", name: "join_previous_session", content: joined)
    assert_equal s1, @db.session_continues(s2)
    assert @db.continued?(s1)
    assert_includes @tools.call("join_previous_session", {}, { session: s2 }), "Error" # once
    assert_nil @sessions.joinable_previous(s1) # one that was joined cannot join further back either
  end
end
