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

  # Moves everything said so far (and the sessions) back in time.
  def hours_pass(hours)
    back = ->(iso) { (Time.iso8601(iso) - hours * 3600).iso8601(3) }
    raw.execute("SELECT id, created_at FROM records").each { raw.execute("UPDATE records SET created_at = ? WHERE id = ?", [back.(_1["created_at"]), _1["id"]]) }
    raw.execute("SELECT id, started_at FROM sessions").each { raw.execute("UPDATE sessions SET started_at = ? WHERE id = ?", [back.(_1["started_at"]), _1["id"]]) }
  end

  def worker(*answers)
    @llm = FakeLLM.new(*answers)
    factory = lambda do |on_status, on_record|
      Mio::Agent.new(db: @db, llm: @llm, tools: @tools, persona: persona, config: default_config, logger: @log, sessions: @sessions,
                     on_status: on_status, on_record: on_record)
    end
    Mio::Worker.new(db: @db, agent_factory: factory, hub: @hub, logger: @log, sessions: @sessions, chats: @chats)
  end

  # Runs the inside's next queued job, as the worker's thread does; the fake
  # model it used.
  def run_next(*answers)
    w = worker(*answers)
    job = @db.claim_job(outside: false) or flunk("nothing queued")
    w.send(:run, job)
    @llm
  end

  def test_a_chat_lives_on_and_is_cut_by_time
    first = say(@chats, "Good morning")
    job = @chats.current
    assert_equal [first["session_id"], "queued", "chat"], [job["session"], job["status"], @db.session(job["session"])["kind"]]
    run_next(answer("Morning!"))
    assert_equal "waiting", @db.job(job["id"])["status"] # it waits; the thread is let go

    second = say(@chats, "Sunny today?") # same chat, same job, queued again
    assert_equal [first["session_id"], job["id"], "queued"], [second["session_id"], @chats.current["id"], @db.job(job["id"])["status"]]
    run_next(answer("Yes!"))
    assert_equal 1, @db.recent_jobs.size # no job per message

    hours_pass(3) # its life is over: a new chat, and the one before ends
    assert_nil @chats.current
    third = say(@chats, "I'm home")
    refute_equal first["session_id"], third["session_id"]
    assert_equal "done", @db.job(job["id"])["status"]
    assert_equal job["session"], @db.previous_chat_session(third["session_id"])["id"]

    # A job that is not the chat is a session of its own, under the session the task was asked in.
    @db.enqueue(mindset: "assistant", input: "Check this", answer_as: "verdict")
    verdict = @db.claim_job(outside: false)
    verdict = @db.claim_job(outside: false) while verdict["mindset"] == "chat"
    s = @sessions.for_job(verdict)
    assert_equal ["verdict", nil], @db.session(s).values_at("kind", "parent_id")
    assert_equal s, @sessions.for_job(@db.job(verdict["id"])) # kept
  end

  # Events neither keep a chat alive nor wait for one: they make one.
  def test_an_event_goes_to_the_chat_alive_or_a_new_one
    say(@chats, "Hi")
    run_next(answer("Hello"))
    hours_pass(2)
    @chats.post_event("task_finished", { "task" => 1, "status" => "done" })
    chat = @chats.current
    assert_equal "queued", chat["status"]
    llm = run_next(answer("Your research is done."))
    assert_equal %w[assistant tool], @db.session_records([chat["session"]]).first(2).map { _1["role"] }
    assert_includes llm.requests.first[:messages].last["content"], "task_finished"
    hours_pass(2)
    assert_nil @chats.current # the answer to an event counted, but no longer
  end

  def test_a_failed_chat_waits_for_input_and_tells_by_its_state
    statuses = []
    @hub.define_singleton_method(:publish) { |ev, data| statuses << data if ev == "status" }
    say(@chats, "Hi")
    run_next # no answer: the model fails
    job = @chats.current
    assert_equal "failed", job["status"]
    assert_equal "failed", statuses.last.dig("chat", "state")
    assert_equal %w[user], @db.session_records([job["session"]]).map { _1["role"] } # nothing recorded for it
    say(@chats, "Are you there?")
    llm = run_next(answer("Sorry, yes!"))
    # The message it did not answer is sent with the new one.
    assert_equal ["Hi", "Are you there?"], llm.requests.first[:messages].drop(1).map { _1["content"].lines.last }
    assert_equal "waiting", @db.job(job["id"])["status"]
    assert_equal({ "session" => job["session"], "job" => job["id"], "state" => "waiting",
                   "through" => @db.last_record(job["session"])["id"] }, statuses.last["chat"])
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
    job = @db.claim_job(outside: false)
    w.send(:run, job)
    assert_equal "queued", @db.job(job["id"])["status"]
    @llm.define_singleton_method(:chat) { |**| raise "timeout" }
    w.send(:run, @db.claim_job(outside: false))
    assert_equal "failed", @db.job(job["id"])["status"] # nothing new came: it stays failed
  end

  # Resting is one step: input that is there is never left waiting.
  def test_a_chat_with_input_left_does_not_rest
    say(@chats, "Hi")
    job = @db.claim_job(outside: false)
    assert_equal "queued", @db.rest_chat(job["id"], job["session"]) # its session ends with a message
    job = @db.claim_job(outside: false)
    mio_said(@db, @db.last_record(job["session"]), "Hello")
    @db.add_event("task_finished", { "task" => 1 })
    assert_equal "queued", @db.rest_chat(job["id"], job["session"]) # an event waits
    job = @db.claim_job(outside: false)
    @db.take_events(job["session"])
    assert_equal "waiting", @db.rest_chat(job["id"], job["session"])
    assert_nil @db.rest_chat(job["id"], job["session"]) # not running
  end

  # Input that nobody would answer: after a crash between writing it and
  # waking the chat, and events left when a chat ended.
  def test_nudge_gets_stranded_input_answered
    say(@chats, "Hi")
    job = @db.claim_job(outside: false)
    @db.rest_job(job["id"]) # as if it rested before the message was written
    assert_equal "waiting", @db.job(job["id"])["status"]
    assert @chats.nudge
    assert_equal "queued", @db.job(job["id"])["status"]
    refute @chats.nudge # nothing more to do

    @db.claim_job(outside: false)
    mio_said(@db, @db.last_record(job["session"]), "Hello")
    @db.rest_job(job["id"])
    hours_pass(2)
    @db.add_event("task_finished", { "task" => 1 }) # no chat alive to take it
    assert @chats.nudge
    refute_equal job["id"], @chats.current["id"]
    assert_equal "queued", @chats.current["status"]
  end

  # A session joined that was cut off in a tool call is closed too, or every
  # request would carry a call with no result.
  def test_a_call_cut_off_in_the_session_joined_is_closed
    first = say(@chats, "Look something up")
    @db.add_record(session_id: first["session_id"], role: "assistant", origin: "model", content: "",
                   tool_calls: [{ "id" => "c1", "function" => { "name" => "status", "arguments" => {} } }])
    @db.finish_job(@chats.current["id"], status: "failed")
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
    task_desk.define_singleton_method(:research) do |content, origin:, origin_job_id:, **|
      db.add_task(scope: "external", kind: "research", proposed: content, content: content, origin: origin, origin_job_id: origin_job_id)
    end
    @tools = Mio::Tools.new(db: @db, sessions: @sessions, task_desk: task_desk)
    say(@chats, "Look up three things")
    run_next(*Array.new(3) { tool_call("create_task", { "question" => "q" }) }, tool_call("create_task", { "question" => "q4" }), answer("Three."))
    assert_equal 3, @db.tasks.size
    assert_includes @db.records.select { _1["role"] == "tool" }.last["content"], "at most 3"
    sleep 0.002 # the next input comes later
    @chats.post_event("task_finished", { "task" => 1 })
    run_next(tool_call("create_task", { "question" => "follow-up" }), answer("And one more."))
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
    s2 = @chats.current["session"]
    llm = run_next(tool_call("join_previous_session", {}), answer("No curry, then!"))
    assert_equal s1, @db.session(s2)["continues"]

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
    assert_equal s2, @chats.current["session"]
    assert_nil @sessions.joinable_previous(s2)
  end

  def test_who_may_join
    exchange(@db, @chats, "Earlier topic", "Yeah")
    hours_pass(3)
    say(@chats, "New topic")
    s2 = @chats.current["session"]
    s1 = @db.previous_chat_session(s2)["id"]
    assert_nil @sessions.joinable_previous(s1) # nothing before the first
    refute_includes @tools.call("join_previous_session", {}, { message_id: 0, session: s2 }), "Joined the previous session"
    refute_includes @tools.call("join_previous_session", {}, { message_id: 0, tainted: true, session: s2 }), "Joined the previous session"
    refute(@tools.definitions("assistant", tainted: true).any? { _1.dig(:function, :name) == "join_previous_session" })
    assert(@tools.definitions("assistant").any? { _1.dig(:function, :name) == "join_previous_session" }) # same list
    assert_nil @db.session(s2)["continues"]
    assert_includes @tools.call("join_previous_session", {}, { session: s2 }), "Joined the previous session"
    assert_includes @tools.call("join_previous_session", {}, { session: s2 }), "Error" # once
    assert_nil @sessions.joinable_previous(s1) # one that was joined cannot join further back either
  end
end
