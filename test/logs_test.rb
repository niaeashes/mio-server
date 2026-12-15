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

  def test_lines_go_to_the_logger_and_the_db_with_their_job_and_session
    @log.info("start")
    Mio::Inferences.with(job_id: 5, session: 3) { @log.warn("in a job") }
    @log.error { "from a block" }
    assert_includes @out.string, "in a job"
    rows = @db.logs
    assert_equal [["error", nil, nil, "from a block"], ["warn", 5, 3, "in a job"], ["info", nil, nil, "start"]],
                 rows.map { _1.values_at("level", "job_id", "session", "text") }
    assert(rows.all? { _1["at"] })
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
    @db.instance_variable_get(:@db).execute("UPDATE logs SET at = ?", [(@now - 15 * 86_400).iso8601(3)])
    @log.info("within the hour") # not pruned again yet
    assert_equal 2, @db.logs.size
    @now += Mio::Logs::PRUNE_SECONDS
    @log.info("later")
    assert_equal ["later", "within the hour"], @db.logs.map { _1["text"] }
  end

  # The chat job, its task's research and the report are three LLM
  # sessions; research and report name the chat's as their parent. The
  # research tool use is logged in the research session.
  def test_each_llm_run_logs_in_its_own_session
    dir = Dir.mktmpdir
    cleanser = Mio::Privacy::Cleanser.new(rules: Mio::Privacy::Rules.new, llm: FakeLLM.new(answer('{"verdict":"ok"}')))
    documents = Mio::Documents.new(dir)
    tools = Mio::Tools.new(db: @db, task_desk: Mio::TaskDesk.new(db: @db, cleanser: cleanser, logger: @log))
    msg = @db.add_message(role: "user", content: "Look up tomorrow's weather")
    @db.enqueue(msg["id"], mindset: "chat")
    agent = Mio::Agent.new(db: @db, llm: FakeLLM.new(tool_call("create_task", { "question" => "Tomorrow's weather in Tokyo" }), answer("a"), answer("b")),
                           tools: tools, persona: persona, config: default_config, logger: @log)
    chat = @db.claim_job(outside: false)
    assert_nil chat["session"] # set when it starts
    Mio::Worker.new(db: @db, agent_factory: ->(_) { agent }, hub: Mio::Hub.new, persona: persona, logger: @log).send(:run, chat)
    chat_session = @db.job(chat["id"])["session"]
    assert_equal "chat", @db.session(chat_session)["kind"]

    research = @db.claim_job(outside: true)
    search = FakeSearch.new([{ title: "Weather", url: "https://ex.com/w", content: "Sunny" }])
    outside = FakeLLM.new(tool_call("web_search", { "query" => "Tokyo weather" }), answer("Sunny"))
    Mio::ResearchWorker.new(db: @db, documents: documents, logger: @log,
                            research_factory: ->(_) { Mio::Research.new(llm: outside, http: { "tavily" => search }, fetcher: nil, max_tool_steps: 2, report_chars: 600, logger: @log) })
                       .run(research)
    research_session = @db.job(research["id"])["session"]
    assert_equal ["research", chat_session], @db.session(research_session).values_at("kind", "parent_id")

    report = @db.claim_job(outside: false) # its document is inspected
    Mio::Worker.new(db: @db, agent_factory: ->(_) { Mio::Agent.new(db: @db, llm: FakeLLM.new(answer("CHECKED")), tools: tools, persona: persona, config: default_config, logger: @log) },
                    hub: Mio::Hub.new, persona: persona, logger: @log, documents: documents).send(:run, report)
    report_session = @db.job(report["id"])["session"]
    assert_equal ["verdict", chat_session], @db.session(report_session).values_at("kind", "parent_id")
    assert_equal 3, [chat_session, research_session, report_session].uniq.size

    assert(@db.logs(session: chat_session).any? { _1["text"].start_with?("tool create_task") })
    research_lines = @db.logs(session: research_session).map { _1["text"] }
    assert(research_lines.any? { _1.start_with?("research web_search") })
    assert(research_lines.any? { _1.start_with?("research job #{research["id"]} done") })
    assert(@db.logs(session: report_session).any? { _1["text"] == "verdict: CHECKED" })
    # The document is born; telling the family is a session of its own too.
    told = @db.claim_job(outside: false)
    Mio::Worker.new(db: @db, agent_factory: ->(_) { Mio::Agent.new(db: @db, llm: FakeLLM.new(answer("Sunny!")), tools: tools, persona: persona, config: default_config, logger: @log) },
                    hub: Mio::Hub.new, persona: persona, logger: @log, documents: documents).send(:run, told)
    told_session = @db.job(told["id"])["session"]
    assert_equal ["reply", chat_session], @db.session(told_session).values_at("kind", "parent_id")
    assert(@db.logs(session: told_session).any? { _1["text"] == "reply: Sunny!" })
  ensure
    FileUtils.rm_rf(dir)
  end

  def test_the_conversation_is_logged_message_and_reply
    msg = @db.add_message(role: "user", content: "Morning", speaker: "user:1", speaker_name: "Emma")
    @db.enqueue(msg["id"], mindset: "chat")
    agent = Mio::Agent.new(db: @db, llm: FakeLLM.new(answer("Morning!")), tools: Mio::Tools.new(db: @db),
                           persona: persona, config: default_config, logger: @log)
    worker = Mio::Worker.new(db: @db, agent_factory: ->(_) { agent }, hub: Mio::Hub.new, persona: persona, logger: @log)
    chat = @db.claim_job
    worker.send(:run, chat)
    texts = @db.logs(session: @db.job(chat["id"])["session"]).map { _1["text"] }.reverse
    assert_includes texts, "message #{msg["id"]} from Emma: Morning"
    assert_includes texts, "reply: Morning!"

    # A job that answers no message, with nothing to say: its input is not logged, its silence is.
    @db.enqueue(0, mindset: "assistant", input: "(Not a message from the user.) Check the schedule", tell: "tell_if")
    hb = @db.claim_job
    quiet = Mio::Agent.new(db: @db, llm: FakeLLM.new(answer("NOTHING_TO_SAY")), tools: Mio::Tools.new(db: @db),
                           persona: persona, config: default_config, logger: @log)
    Mio::Worker.new(db: @db, agent_factory: ->(_) { quiet }, hub: Mio::Hub.new, persona: persona, logger: @log).send(:run, hb)
    texts = @db.logs(session: @db.job(hb["id"])["session"]).map { _1["text"] }
    assert_includes texts, "silent (NOTHING_TO_SAY): NOTHING_TO_SAY"
    refute(texts.any? { _1.start_with?("message ", "reply:") })
  end

  def test_jobs_from_before_sessions_are_in_none_until_they_run
    @db.instance_variable_get(:@db).execute("INSERT INTO jobs (message_id, mindset, status, created_at) VALUES (0, 'assistant', 'done', 'x')")
    assert_nil @db.recent_jobs.first["session"]
  end

  def test_logs_api_lists_filters_pages_and_says_what_each_session_is
    sessions = Mio::Sessions.new(db: @db)
    msg = @db.add_message(role: "user", content: "Hello")
    @db.enqueue(msg["id"], mindset: "chat")
    chat = @db.claim_job
    chat_session = sessions.for_job(chat)
    task = @db.add_task(scope: "external", kind: "research", proposed: { "question" => "Take an umbrella" },
                        content: { "question" => "Take an umbrella" }, origin: "chat", tell: "tell")
    @db.enqueue(0, mindset: "assistant", input: "x", payload: { "task_id" => task["id"] })
    scheduled = @db.claim_job
    task_session = sessions.for_job(scheduled)
    @log.info("boot")
    Mio::Inferences.with(job_id: chat["id"], session: chat_session) { @log.info("chat 1"); @log.info("chat 2") }
    Mio::Inferences.with(job_id: scheduled["id"], session: task_session) { @log.info("task") }
    app = signed_in_app(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona, sessions: sessions)
    get = ->(p) { JSON.parse(app.call(Rack::MockRequest.env_for(p))[2].join) }

    all = get.("/api/logs")
    assert_equal ["task", "chat 2", "chat 1", "boot"], all["logs"].map { _1["text"] }
    assert_equal %w[id at level job_id session text], all["logs"].first.keys
    assert_equal [[task_session, "reply", "Take an umbrella", nil], [chat_session, "chat", "Hello", nil]],
                 all["sessions"].map { _1.values_at("id", "kind", "title", "parent_id") }
    assert_equal %w[id kind started_at ended_at parent_id title], all["sessions"].first.keys

    one = get.("/api/logs?session=#{chat_session}")
    assert_equal ["chat 2", "chat 1"], one["logs"].map { _1["text"] }
    assert_equal [chat_session], one["sessions"].map { _1["id"] }

    first = all["logs"].last["id"]
    assert_equal ["chat 1"], get.("/api/logs?session=#{chat_session}&before=#{first + 2}")["logs"].map { _1["text"] }
    assert_equal ["task", "chat 2"], get.("/api/logs?after=#{first + 1}")["logs"].map { _1["text"] }
    assert_equal ["task"], get.("/api/logs?limit=1")["logs"].map { _1["text"] }
    assert_equal 4, get.("/api/logs?limit=x&session=y")["logs"].size # not numbers: ignored
    assert_equal chat_session, get.("/api/status")["jobs"].find { _1["id"] == chat["id"] }["session"]
  end
end
