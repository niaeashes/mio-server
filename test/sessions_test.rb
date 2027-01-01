require_relative "test_helper"
require "stringio"

class SessionsTest < Minitest::Test
  include TestHelpers

  def setup
    @shift = 0
    @clock = -> { Time.now + @shift }
    @db = Mio::DB.new(":memory:", clock: @clock)
    @sessions = Mio::Sessions.new(db: @db, gap_minutes: 60)
    @hub = Mio::Hub.new
    @chats = Mio::Chats.new(db: @db, sessions: @sessions, hub: @hub, clock: @clock)
    @log = Mio::Logs::Recorder.new(Logger.new(StringIO.new), db: @db, keep_days: 14)
    @tools = Mio::Tools.new(db: @db, sessions: @sessions)
  end

  # What was said is appended only: the DB refuses to change or take it back.
  def test_records_are_never_changed
    say(@chats, "Hi")
    raw = @db.instance_variable_get(:@db)
    assert_raises(SQLite3::ConstraintException) { raw.execute("UPDATE records SET content = 'x'") }
    assert_raises(SQLite3::ConstraintException) { raw.execute("DELETE FROM records") }
    assert_equal ["Hi"], @db.records(limit: 10).map { _1["content"] }
  end

  # A chat's calls of a tool are found by the calls' names, not by the
  # name written somewhere in the call (an argument that quotes it).
  def test_chat_calls_are_found_by_the_tool_called
    say(@chats, "Hi")
    session = @chats.current
    mark = @db.records(limit: 10).last["id"]
    quoting = { "id" => Mio::ID.new, "function" => { "name" => "reply", "arguments" => { "text" => "\"answer_task\"" } } }
    calling = { "id" => Mio::ID.new, "function" => { "name" => "answer_task", "arguments" => {} } }
    @db.add_record(session_id: session, role: "assistant", content: "", tool_calls: [quoting])
    rec = @db.add_record(session_id: session, role: "assistant", content: "", tool_calls: [calling])
    assert_equal [[calling["id"], rec["id"]]], @db.chat_calls("answer_task", after: mark).map { _1.values_at("id", "record_id") }
  end

  # Moves the clock forward: what was said so far is that much older.
  # Records are never changed, so the time moves, not they.
  def hours_pass(hours) = @shift += hours * 3600

  def worker(*answers)
    @llm = FakeLLM.new(*answers)
    factory = lambda do |on_status, on_record|
      Mio::Agent.new(db: @db, llm: @llm, tools: @tools, persona: persona, config: default_config, logger: @log, sessions: @sessions,
                     on_status: on_status, on_record: on_record, clock: @clock)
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
    refute_includes [session, third["session_id"]], task["session_id"]
    assert_equal third["session_id"], @sessions.parent(task)
    assert_equal %w[task middle], @db.jobs.get(task["session_id"]).values_at("kind", "priority")
    @db.add_record(session_id: task["session_id"], role: "user", content: "Check this")
    refute @db.chat_session?(task["session_id"])
    assert_equal third["session_id"], @db.latest_chat_session
  end

  # An event of a kind the users are told nothing of is not kept.
  def test_an_event_of_no_known_kind_is_refused
    assert_raises(ArgumentError) { @chats.post_event("approval_requested", { "task" => 1 }) }
    assert_empty @db.events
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
  # the tasks and the records: what has input left runs, and a task with a
  # call left open too: its tool says whether it still waits (TasksTest).
  def test_a_restart_queues_again_what_has_input_left
    say(@chats, "Hi") # the chat, cut off before it answered
    asked = @db.add_task(content: { "question" => "Asks the users" })
    @db.start_task(asked["id"])
    @db.add_record(session_id: asked["session_id"], role: "user", content: "x")
    @db.add_record(session_id: asked["session_id"], role: "assistant", content: "",
                   tool_calls: [{ "id" => "q", "function" => { "name" => "ask_user", "arguments" => { "question" => "?" } } }])
    queued = @db.add_task(content: { "question" => "Not started" })
    done = @db.add_task(content: { "question" => "Done" })
    @db.end_task(done["id"], status: "done")

    @db.instance_variable_set(:@jobs, Mio::Jobs.new(@db)) # a new process: no jobs
    hours_pass(3) # even when the chat's life is over by then
    Mio::Workers.new([], db: @db, hub: @hub, chats: @chats).start
    assert_equal [@db.latest_chat_session, asked["session_id"], queued["session_id"]].sort,
                 [@db.latest_chat_session, asked["session_id"], queued["session_id"]].map { @db.jobs.get(_1)["session"] }.sort
    assert_nil @db.jobs.get(done["session_id"])
    assert_equal({ "running" => 0, "queued" => 3 }, @db.jobs.counts)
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
    refute_includes @tools.call("join_previous_session", {}, { message_id: nil, session: s2 }), "Joined the previous session"
    assert(@tools.definitions("chat").any? { _1.dig(:function, :name) == "join_previous_session" })
    assert_nil @db.session_continues(s2)
    joined = @tools.call("join_previous_session", {}, { session: s2 })
    assert joined.start_with?(Mio::Sessions::JOINED)
    # Joined by the call, as the audit says; not by the wording of its result.
    assert_equal s1, @db.session_continues(s2)
    assert_equal [{ "previous" => s1 }], @db.audit(kind: "session_joined", session: s2).map { _1["detail"] }
    assert_empty @db.session_records([s2]).select { _1["role"] == "tool" }
    assert @db.continued?(s1)
    assert_includes @tools.call("join_previous_session", {}, { session: s2 }), "Error" # once
    assert_nil @sessions.joinable_previous(s1) # one that was joined cannot join further back either
  end
end
