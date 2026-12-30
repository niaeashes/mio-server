require_relative "test_helper"
require "rack/mock"
require "stringio"

class LogsTest < Minitest::Test
  include TestHelpers

  def setup
    @db = Mio::DB.new(":memory:")
    @out = StringIO.new
    @now = Time.now
    @log = Mio::Logs::Recorder.new(Logger.new(@out), db: @db, keep_days: 14, clock: -> { @now })
  end

  def test_lines_go_to_the_logger_and_the_db_with_their_session
    @log.info("start")
    session = Mio::ID.new
    Mio::Inferences.with(session: session) { @log.warn("in a job") }
    @log.error { "from a block" }
    assert_includes @out.string, "in a job"
    rows = @db.logs
    assert_equal [["error", nil, "from a block"], ["warn", session, "in a job"], ["info", nil, "start"]],
                 rows.map { _1.values_at("level", "session_id", "text") }
    assert(rows.all? { _1["created_at"] })
  end

  def test_long_lines_are_cut_and_a_broken_db_does_not_fail_the_caller
    @log.info("x" * 10_000)
    assert_equal Mio::Logs::MAX_CHARS, @db.logs.first["text"].length
    broken = Object.new
    def broken.add_log(**) = raise(SQLite3::Exception, "disk full")
    log = Mio::Logs::Recorder.new(Logger.new(@out), db: broken, keep_days: 14)
    log.info("still here")
    assert_includes @out.string, "still here"
    assert_includes @out.string, "could not record a log line"
  end

  def test_old_lines_are_deleted_after_keep_days
    @log.info("first") # prunes now (nothing old yet)
    @db.instance_variable_get(:@db).execute("UPDATE logs SET created_at = ?", [(@now - 15 * 86_400).iso8601(3)])
    @log.info("within the hour") # not pruned again yet
    assert_equal 2, @db.logs.size
    @now += Mio::Logs::PRUNE_SECONDS
    @log.info("later")
    assert_equal ["later", "within the hour"], @db.logs.map { _1["text"] }
  end

  # The chat and its task's outside job are two LLM sessions; the outside
  # job names the chat's as its parent. The outside job's tool use is
  # logged in its session.
  def test_each_llm_run_logs_in_its_own_session
    sessions = Mio::Sessions.new(db: @db)
    chats = Mio::Chats.new(db: @db, sessions: sessions, logger: @log)
    tools = Mio::Tools.new(db: @db, task_desk: Mio::TaskDesk.new(db: @db, logger: @log))
    worker = lambda do |llm|
      Mio::Worker.new(db: @db, hub: Mio::Hub.new, logger: @log, chats: chats,
                      agent_factory: ->(*) { Mio::Agent.new(db: @db, llm: llm, tools: tools, persona: persona, config: default_config, logger: @log, sessions: sessions) })
    end
    say(chats, "Look up tomorrow's weather")
    chat = @db.jobs.claim
    chat_session = chat["session"]
    assert @db.chat_session?(chat_session)
    worker.(FakeLLM.new(tool_call("status", {}), tool_call("start_task", { "question" => "Tomorrow's weather in Tokyo" }), answer("a"))).send(:run, chat)

    task_job = @db.jobs.claim
    search = FakeSearch.new([{ title: "Weather", url: "https://ex.com/w", content: "Sunny" }])
    outside = FakeLLM.new(tool_call("web_search", { "query" => "Tokyo weather" }), answer("Sunny"))
    outside_worker(db: @db, logger: @log, chats: chats, sessions: sessions, llm: outside,
                   tools: web_tools(@db, clients: { "tavily" => search }))
      .run(task_job)
    outside_session = task_job["session"]
    assert_equal chat_session, sessions.parent(@db.task(task_job["task_id"]))
    refute @db.chat_session?(outside_session)

    assert(@db.logs(session: chat_session).any? { _1["text"].start_with?("tool start_task") })
    outside_lines = @db.logs(session: outside_session).map { _1["text"] }
    assert(outside_lines.any? { _1.start_with?("tool web_search") })
    assert(outside_lines.any? { _1.start_with?("session #{outside_session} start (task ") })
    # The task's end is told to the chat, in its session: no session of its own.
    told = @db.jobs.claim
    assert_equal chat_session, told["session"]
    worker.(FakeLLM.new(answer("Done!"))).send(:run, told)
    assert(@db.logs(session: chat_session).any? { _1["text"] == "answer: Done!" })
    assert(@db.logs(session: chat_session).any? { _1["text"] == "session #{chat_session}: 1 event(s) delivered" })
  end

  def test_the_conversation_is_logged_message_and_answer
    chats = Mio::Chats.new(db: @db, sessions: Mio::Sessions.new(db: @db), logger: @log)
    msg = say(chats, "Morning")
    agent = Mio::Agent.new(db: @db, llm: FakeLLM.new(answer("Morning!")), tools: Mio::Tools.new(db: @db),
                           persona: persona, config: default_config, logger: @log)
    worker = Mio::Worker.new(db: @db, agent_factory: ->(*) { agent }, hub: Mio::Hub.new, logger: @log, chats: chats)
    chat = @db.jobs.claim
    worker.send(:run, chat)
    texts = @db.logs(session: chat["session"]).map { _1["text"] }.reverse
    assert_includes texts, "message #{msg["id"]} from Emma: Morning"
    assert_includes texts, "answer: Morning!"
    assert_includes texts, "session #{chat["session"]} waits"
  end

  def test_logs_api_lists_filters_pages_and_says_what_each_session_is
    sessions = Mio::Sessions.new(db: @db)
    say(chats_for(@db, sessions: sessions), "Hello")
    chat_session = @db.jobs.claim["session"]
    task = @db.add_task(content: { "question" => "Take an umbrella" }, origin_session: chat_session)
    task_session = task["session_id"]
    @log.info("boot")
    Mio::Inferences.with(session: chat_session) { @log.info("chat 1"); @log.info("chat 2") }
    Mio::Inferences.with(session: task_session) { @log.info("task") }
    app = signed_in_app(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona, sessions: sessions)
    get = ->(p) { JSON.parse(app.call(Rack::MockRequest.env_for(p))[2].join) }

    all = get.("/api/logs")
    assert_equal ["task", "chat 2", "chat 1", "boot"], all["logs"].map { _1["text"] }
    assert_equal %w[id created_at level session_id text], all["logs"].first.keys
    assert_equal [[task_session, "task", "Take an umbrella", chat_session], [chat_session, "chat", "Hello", nil]],
                 all["sessions"].map { _1.values_at("id", "kind", "title", "parent_id") }
    assert_equal %w[id kind started_at ended_at parent_id title], all["sessions"].first.keys

    one = get.("/api/logs?session=#{chat_session}")
    assert_equal ["chat 2", "chat 1"], one["logs"].map { _1["text"] }
    assert_equal [chat_session], one["sessions"].map { _1["id"] }

    chat2, chat1 = all["logs"][1]["id"], all["logs"][2]["id"]
    assert_equal ["chat 1"], get.("/api/logs?session=#{chat_session}&before=#{chat2}")["logs"].map { _1["text"] }
    assert_equal ["task", "chat 2"], get.("/api/logs?after=#{chat1}")["logs"].map { _1["text"] }
    assert_equal ["task"], get.("/api/logs?limit=1")["logs"].map { _1["text"] }
    assert_equal 4, get.("/api/logs?limit=x&session=y")["logs"].size # not a number, not an id: ignored
    assert_equal task_session, get.("/api/status")["tasks"].find { _1["id"] == task["id"] }["session_id"]
  end
end
