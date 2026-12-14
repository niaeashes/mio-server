require_relative "test_helper"
require "stringio"

class SessionsTest < Minitest::Test
  include TestHelpers

  T0 = Time.iso8601("2026-12-14T10:00:00+09:00")

  def setup
    @db = Mio::DB.new(":memory:")
    @sessions = Mio::Sessions.new(db: @db, gap_minutes: 60)
    @log = Mio::Logs::Recorder.new(Logger.new(StringIO.new), db: @db, keep_days: 14)
    @tools = Mio::Tools.new(db: @db, sessions: @sessions)
  end

  def raw = @db.instance_variable_get(:@db)

  # A message as if written at `at`.
  def say(content, at:, role: "user", reply_to: nil)
    m = @db.add_message(role: role, content: content, reply_to: reply_to, speaker_name: role == "user" ? "Emma" : nil)
    raw.execute("UPDATE messages SET created_at = ? WHERE id = ?", [at.iso8601(3), m["id"]])
    @db.message(m["id"])
  end

  def turn(text, reply, at:)
    m = say(text, at: at)
    say(reply, at: at + 60, role: "assistant", reply_to: m["id"])
    m
  end

  # Runs the job of a family message (or a heartbeat) through the worker;
  # returns the fake model, which recorded what it was sent.
  def run_job(job, *answers)
    llm = FakeOllama.new(*answers)
    agent = Mio::Agent.new(db: @db, ollama: llm, tools: @tools, persona: persona, config: default_config, logger: @log, sessions: @sessions,
                           heartbeat: "- Check the schedule")
    Mio::Worker.new(db: @db, agent_factory: ->(_) { agent }, hub: Mio::Hub.new, persona: persona, logger: @log, sessions: @sessions)
               .send(:run, job)
    llm
  end

  def chat_job(message)
    @db.enqueue(message["id"])
    @db.claim_job
  end

  def test_chat_sessions_are_cut_by_time_and_other_jobs_are_their_own
    a = turn("Good morning", "Morning", at: T0)
    s1 = @sessions.chat_session_for(a)
    assert_equal ["chat", a["id"]], @db.session(s1).values_at("kind", "start_message_id")
    b = say("Sunny today?", at: T0 + 30 * 60) # 29 minutes after the reply
    assert_equal s1, @sessions.chat_session_for(b)
    c = say("I'm home", at: T0 + 3 * 3600)
    s2 = @sessions.chat_session_for(c)
    refute_equal s1, s2
    assert_equal c["id"], @db.session(s2)["start_message_id"]
    assert_equal s1, @db.previous_chat_session(s2)["id"]

    # A job keeps the session it was given (a resumed job too).
    job = chat_job(c)
    assert_equal s2, @sessions.for_job(job)
    assert_equal s2, @sessions.for_job(@db.job(job["id"]))
    @db.enqueue(0, kind: "heartbeat")
    hb = @db.claim_job
    s3 = @sessions.for_job(hb)
    assert_equal ["heartbeat", nil], @db.session(s3).values_at("kind", "start_message_id")
    assert_equal s2, @db.latest_chat_session["id"] # a heartbeat does not end the chat session
  end

  def test_the_first_chat_session_of_an_older_database_keeps_the_window
    a = turn("Earlier topic", "Yeah", at: T0)
    b = turn("Continued", "Yeah", at: T0 + 120)
    @db.set_meta(Mio::Agent::WINDOW_META_KEY, b["id"])
    c = say("Continued further", at: T0 + 300)
    assert_equal b["id"], @db.session(@sessions.chat_session_for(c))["start_message_id"]
    refute_nil a
  end

  def test_a_new_chat_session_sees_only_itself_and_hears_of_the_one_before
    @sessions.chat_session_for(turn("Let's have curry for dinner", "Sounds good", at: T0))
    c = say("I'm home", at: T0 + 3 * 3600)
    llm = run_job(chat_job(c), answer("Welcome back"), answer("Welcome back!"))
    sent = llm.requests.first[:messages]
    assert_equal %w[system user], sent.map { _1["role"] } # nothing of the earlier session
    latest = sent.last["content"]
    assert_includes latest, "A new session starts here"
    assert_includes latest, "\"Let's have curry for dinner\" -> \"Sounds good\""
    assert_includes latest, "join_previous_session"
    assert_includes latest, "I'm home"

    # A heartbeat is a session of its own, with the latest chat session as its preface.
    @db.enqueue(0, kind: "heartbeat")
    hb = run_job(@db.claim_job, answer("HEARTBEAT_OK"))
    contents = hb.requests.first[:messages].map { _1["content"].to_s }
    assert(contents.any? { _1.include?("I'm home") })
    refute(contents.any? { _1.include?("curry for dinner") })
    refute(contents.last.include?("join_previous_session")) # only chat jobs may join
  end

  def test_joining_the_previous_session_shows_it_at_once_and_moves_the_job_there
    first = turn("Let's have curry for dinner", "Sounds good", at: T0)
    s1 = @sessions.chat_session_for(first)
    c = say("Actually, forget what I said earlier", at: T0 + 3 * 3600)
    job = chat_job(c)
    llm = run_job(job, tool_call("join_previous_session", {}), answer("No curry, then"), answer("No curry, then!"))
    s2 = @db.session(s1 + 1)
    assert_equal ["chat", s1], s2.values_at("kind", "joined_into")

    # After the tool, the request carries the earlier session's turns.
    before, after = llm.requests[0][:messages], llm.requests[1][:messages]
    refute(before.any? { _1["role"] == "user" && _1["content"].end_with?("Let's have curry for dinner") })
    assert(after.any? { _1["role"] == "user" && _1["content"].end_with?("Let's have curry for dinner") })
    assert_equal "tool", after.last["role"]
    assert_includes after.last["content"], "Joined the previous session"

    # The job, its log lines (also those after the join) and the window moved.
    assert_equal s1, @db.job(job["id"])["session"]
    lines = @db.logs.select { _1["job_id"] == job["id"] }
    assert_equal [s1], lines.map { _1["session"] }.uniq
    assert(lines.any? { _1["text"] == "reply: No curry, then!" })
    assert_equal first["id"], @db.meta(Mio::Agent::WINDOW_META_KEY).to_i
    assert_equal s1, @sessions.resolve(s2["id"])

    # The next message continues there; that session cannot go further back.
    d = say("So what shall we have?", at: Time.iso8601(@db.messages.last["created_at"]) + 600) # the reply was stored just now
    assert_equal s1, @sessions.chat_session_for(d)
    assert_nil @sessions.joinable_previous(s1)
  end

  # Joined in the DB, but the job stopped before its state was saved: on
  # resuming, the history is rebuilt from the session it is in now.
  def test_a_job_resumed_after_joining_sees_the_joined_history
    @sessions.chat_session_for(turn("Let's have curry for dinner", "Sounds good", at: T0))
    c = say("Forget what I said earlier", at: T0 + 3 * 3600)
    job = chat_job(c)
    s2 = @sessions.for_job(job)
    agent = Mio::Agent.new(db: @db, ollama: FakeOllama.new, tools: @tools, persona: persona, config: default_config, sessions: @sessions)
    @db.save_job_state(job["id"], agent.send(:initial_state, c, kind: "chat", session: s2))
    @sessions.join_previous(s2)
    llm = run_job(@db.job(job["id"]), answer("Forgotten"), answer("Forgotten!"))
    assert(llm.requests.first[:messages].any? { _1["role"] == "user" && _1["content"].end_with?("Let's have curry for dinner") })
  end

  def test_who_may_join
    @sessions.chat_session_for(turn("Earlier topic", "Yeah", at: T0))
    c = say("New topic", at: T0 + 3 * 3600)
    s2 = @sessions.chat_session_for(c)
    s1 = @db.previous_chat_session(s2)["id"]
    assert_nil @sessions.joinable_previous(s1) # nothing before the first
    refute_includes @tools.call("join_previous_session", {}, { kind: "heartbeat", session: s2 }), "Joined the previous session"
    refute_includes @tools.call("join_previous_session", {}, { kind: "report", session: s2 }), "Joined the previous session"
    refute(@tools.definitions("report").any? { _1.dig(:function, :name) == "join_previous_session" })
    assert(@tools.definitions("heartbeat").any? { _1.dig(:function, :name) == "join_previous_session" }) # same list (cache)
    assert_nil @db.session(s2)["joined_into"]
    assert_includes @tools.call("join_previous_session", {}, { kind: "chat", session: s2 }), "Joined the previous session"
    assert_includes @tools.call("join_previous_session", {}, { kind: "chat", session: s1 }), "Error" # once
  end
end
