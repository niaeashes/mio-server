require_relative "test_helper"

class TasksTest < Minitest::Test
  include TestHelpers
  # Cleanser stand-in for the inside model: answers every check with `verdict`.
  def checker(verdict = { "verdict" => "ok" }) = FakeLLM.new(*Array.new(5) { answer(JSON.generate(verdict)) })

  def setup
    @db = Mio::DB.new(":memory:")
    @dir = Dir.mktmpdir
    @terms = File.join(@dir, "private_terms.txt")
    File.write(@terms, "# family names and such\nSakura Elementary\nYamada\n")
    @cfg = Mio::Config.new(config_values)
    @hub = Mio::Hub.new
    @sessions = Mio::Sessions.new(db: @db)
    @chats = Mio::Chats.new(db: @db, sessions: @sessions, hub: @hub)
    @queued = 0
  end

  def teardown = FileUtils.rm_rf(@dir)

  def rules = Mio::Privacy::Rules.new(path: @terms, db: @db)

  def cleanser(llm = checker) = Mio::Privacy::Cleanser.new(rules: rules, llm: llm)

  def desk(llm = checker, cleanser: self.cleanser(llm)) = Mio::TaskDesk.new(db: @db, cleanser: cleanser, on_queued: -> { @queued += 1 })

  def tools(desk = self.desk) = Mio::Tools.new(db: @db, task_desk: desk)

  # A task as the desk leaves it (content: what was cleansed), and its job
  # run with these answers, as the family's web search Mindset. Returns
  # [the model, the task].
  def run_task(*answers, question:, urls: [], extra: {}, search: FakeSearch.new([]), fetcher: FakeFetcher.new, mindset: WEB_SEARCH)
    task = @db.add_task(scope: "external", proposed: {})
    content = { "question" => question, "urls" => urls }.merge(extra)
    @db.cleanse_task(task["id"], content)
    @db.queue_task(task["id"], input: Mio::Prompts.task_input(content))
    llm = FakeLLM.new(*answers)
    web = Mio::WebTools.new(http: { "tavily" => search }, fetcher: fetcher)
    outside_worker(db: @db, llm: llm, web: web, mindsets: StoreOf.new([mindset]), chats: @chats)
      .run(@db.claim_job)
    [llm, @db.task(task["id"])]
  end

  def names(defs) = Array(defs).map { _1.dig(:function, :name) }

  # A family message in the chat. Pasted URLs are found in the messages themselves.
  def chat(text, speaker_name: "Emma") = say(@chats, text, name: speaker_name)

  def agent(llm, tools) = Mio::Agent.new(db: @db, llm: llm, tools: tools, persona: persona, config: @cfg, sessions: @sessions)

  # A Worker for tasks' jobs on this model; the family has the web search Mindset.
  def task_worker(llm = nil, logger: Logger.new(File::NULL), **opts)
    outside_worker(db: @db, llm: llm, logger: logger, tools: tools, chats: @chats, **opts)
  end

  def worker(agent) = Mio::Worker.new(db: @db, agent_factory: ->(*) { agent }, hub: @hub, logger: Logger.new(File::NULL),
                                      sessions: @sessions, chats: @chats)

  # Runs the inside's next job with these answers; the fake model.
  def run_inside(*answers, tools: self.tools)
    llm = FakeLLM.new(*answers)
    worker(agent(llm, tools)).send(:run, @db.claim_job)
    llm
  end

  # Asks for a task from the chat; returns it.
  def ask_task(question = "q")
    chat("Look it up")
    run_inside(tool_call("create_task", { "question" => question }), answer("a"))
    @db.task(1)
  end

  # The events the chat was given, from the record.
  def told = @db.events.map { _1["body"] }

  # --- the outside -------------------------------------------------------------

  def test_outside_has_only_web_tools_and_sees_only_the_task
    assert_equal %w[web_fetch], names(Mio::WebTools::TOOLS) # web search is a toolset
    # Built-in tools first, then the ones a toolset brings.
    assert_equal %w[web_fetch web_search], names(WEB_SEARCH.definitions)
    # A job's task carries only what was cleansed; anything else on it does not go.
    llm, task = run_task(answer("Sunny."), question: "Weather in Tokyo on December 14, 2026",
                         extra: { "queries" => ["Tokyo weather"], "requested_by" => "Emma", "result" => "earlier result" })
    req = llm.requests.first
    assert_equal %w[web_fetch web_search], names(req[:tools])
    sent = req[:messages].map { _1["content"] }.join("\n")
    assert_includes sent, "Weather in Tokyo on December 14, 2026"
    refute_includes sent, "Tokyo weather" # an older task's search terms do not go out
    refute_includes sent, "Emma"
    refute_includes sent, "earlier result"
    refute_includes sent, persona.body
    assert_equal 2, req[:messages].size # system + the task: no history
    # The job ended: the task is done.
    assert_equal ["done", nil], task.values_at("status", "error")
  end

  def test_outside_searches_and_fetches
    search = FakeSearch.new([{ title: "Weather", url: "https://w.example/tenki#top", content: "Sunny" }])
    fetcher = FakeFetcher.new
    llm, task = run_task(
      tool_call("web_search", { "query" => "Tokyo weather" }),
      tool_call("web_fetch", { "url" => "https://w.example/tenki" }),
      answer("Tokyo will be sunny tomorrow."),
      question: "Tomorrow's weather in Tokyo", search: search, fetcher: fetcher,
    )
    assert_equal ["https://w.example/tenki"], fetcher.urls # a URL a tool returned may be fetched
    assert_includes llm.requests[2][:messages].last["content"], "This is the body."
    assert_equal "done", task["status"]
  end

  def test_outside_fetch_refuses_urls_outside_the_task
    fetcher = FakeFetcher.new
    llm, = run_task(
      tool_call("web_fetch", { "url" => "https://evil.example/?q=secret" }),
      tool_call("web_fetch", { "url" => "https://pasted.example/a" }),
      answer("Could not find out"),
      question: "Key points of this page", urls: ["https://pasted.example/a"], fetcher: fetcher,
    )
    assert_equal ["https://pasted.example/a"], fetcher.urls
    assert_includes llm.requests[1][:messages].last["content"], "cannot be fetched"

    # A new task does not inherit what the last one was allowed.
    fetcher = FakeFetcher.new
    run_task(tool_call("web_fetch", { "url" => "https://pasted.example/a" }), answer("None"), question: "Another question", fetcher: fetcher)
    assert_empty fetcher.urls
  end

  # Past its steps, a job is offered no tool and finishes.
  def test_outside_runs_out_of_steps_then_sums_up
    three = Mio::Mindsets::Mindset.new(**WEB_SEARCH.to_h, max_tool_steps: 3)
    llm, task = run_task(*Array.new(3) { tool_call("web_search", { "query" => "x" }) }, answer("Summary"),
                         question: "q", mindset: three)
    assert_equal 4, llm.requests.size
    assert_nil llm.requests[3][:tools]
    assert_equal Mio::Agent::FINISH, llm.requests[3][:messages].last["content"]
    assert_equal "done", task["status"]
  end

  # --- cleansing ---------------------------------------------------------------

  def test_rules_refuse_private_things
    # The speaker's name stays in katakana: names are matched after NFKC, half-width kana included.
    chat("Hi", speaker_name: "カイト")
    r = rules
    ok = ->(task) { r.check({ "question" => "", "urls" => [] }.merge(task)) }
    assert_nil ok.({ "question" => "Weather in Tokyo on December 14, 2026 (12-14)" })
    assert_match(/private term/, ok.({ "question" => "Sakura Elementary event" }))
    assert_match(/private term/, ok.({ "question" => "ｶｲﾄ birthday" }))      # a speaker; half-width kana
    assert_match(/phone number/, ok.({ "question" => "Whose number is 090-1234-5678" }))
    assert_match(/phone number/, ok.({ "question" => "０３（１２３４）５６７８" })) # full-width digits stay Japanese
    assert_match(/email address/, ok.({ "question" => "foo.bar@example.co.jp" }))
    # 〒 and 丁目 stay: Japanese postal codes and addresses.
    assert_match(/postal code/, ok.({ "question" => "Around 〒150-0001" }))
    assert_match(/street address/, ok.({ "question" => "A shop in Jingumae 3丁目" }))
    assert_match(/street address/, ok.({ "question" => "A shop at 1-2-3" }))
    # URLs: query and fragment too, percent-decoded.
    assert_match(/private term/, ok.({ "urls" => ["https://ex.com/search?q=%59%61%6D%61%64%61"] }))
    assert_match(/email address/, ok.({ "urls" => ["https://ex.com/#to=a@b.jp"] }))
    assert_nil ok.({ "urls" => ["https://ex.com/news/2026-12-13/article"] })
  end

  def test_rule_hit_blocks_without_asking_the_model_or_going_out
    llm = checker
    out = tools(desk(llm)).create_task({ "question" => "Hospitals near Mr. Yamada's house" }, { message_id: 1 })
    assert_includes out, "must not go outside"
    assert_empty llm.requests
    task = @db.task(1)
    assert_equal ["blocked", "external"], task.values_at("status", "scope")
    assert_match(/yamada/i, task["blocked_reason"])
    # What the model wrote is kept apart; nothing was made to go out.
    assert_equal "Hospitals near Mr. Yamada's house", task["proposed"]["question"]
    assert_nil task["content"]
    assert_nil @db.claim_job
    assert_equal 0, @queued
  end

  # Calls `before` with each call, then passes it on.
  class Spy
    def initialize(inner, before) = (@inner, @before = inner, before)
    def check(content) = (@before.call; @inner.check(content))
    def chat(**kw) = (@before.call; @inner.chat(**kw))
  end

  def test_external_task_moves_through_its_states
    seen = []
    status = -> { seen << @db.task(1)["status"] }
    fixed = { "verdict" => "fixed", "question" => "Typical length of elementary school winter break", "urls" => [] }
    t = tools(desk(cleanser: Spy.new(cleanser(checker(fixed)), status)))
    t.create_task({ "question" => "Emma's school winter break" }, { message_id: 1 })
    task = @db.task(1)
    assert_equal "queued", task["status"]
    # What the model wrote and what goes out are kept apart.
    assert_equal({ "question" => "Emma's school winter break", "urls" => [] }, task["proposed"])
    assert_equal({ "question" => "Typical length of elementary school winter break", "urls" => [] }, task["content"])

    outside = FakeLLM.new(answer("From late December"))
    task_worker(Spy.new(outside, status)).run(@db.claim_job)
    task = @db.task(1)
    assert_equal "done", task["status"]
    # proposed while being cleansed, running while being looked up.
    assert_equal %w[proposed running], seen.uniq
    # The outside was given the cleansed content only.
    sent = outside.requests.first[:messages].map { _1["content"] }.join("\n")
    assert_includes sent, "Typical length of elementary school winter break"
    refute_includes sent, "Emma"
  end

  def test_tasks_only_move_forward
    task = @db.add_task(scope: "internal", proposed: { "question" => "q" })
    assert_equal "proposed", task["status"]
    assert_raises(ArgumentError) { @db.queue_task(task["id"], input: "q") } # not cleansed yet
    @db.cleanse_task(task["id"], { "question" => "q" })
    @db.block_task(task["id"], "x") # too late to block
    assert_equal "cleansed", @db.task(task["id"])["status"]
    @db.queue_task(task["id"], input: "q")
    assert_equal ["queued", "internal"], @db.task(task["id"]).values_at("status", "scope")
  end

  def test_model_generalizes_and_rules_run_again
    fixed = { "verdict" => "fixed", "question" => "Typical length of elementary school winter break",
              "urls" => ["https://made.up/"], "reason" => "removed the name" }
    out = tools(desk(checker(fixed))).create_task({ "question" => "When is Emma's school winter break" }, { message_id: 7 })
    assert_includes out, "Typical length of elementary school winter break"
    task = @db.task(1)
    assert_equal "queued", task["status"]
    assert_equal({ "question" => "Typical length of elementary school winter break", "urls" => [] }, task["content"])
    assert_equal "When is Emma's school winter break", task["proposed"]["question"]
    assert_equal({ "task_id" => 1 }, @db.claim_job["payload"])
    # What went out is in the call's result (the app shows it); asked after message 7.
    assert_includes out, "What went outside:\nTypical length of elementary school winter break\n"
    assert_equal 7, task["reply_to"]
    assert_equal 1, @queued

    # A rewrite that still breaks a rule is blocked.
    bad = fixed.merge("question" => "Sakura Elementary winter break")
    tools(desk(checker(bad))).create_task({ "question" => "My kid's school winter break" }, {})
    assert_equal "blocked", @db.task(2)["status"]
    assert_nil @db.task(2)["content"]
    assert_match(/even after fixing/, @db.task(2)["blocked_reason"])
  end

  def test_model_blocks_and_doubt_blocks
    tools(desk(checker({ "verdict" => "blocked", "reason" => "about a family member's illness" }))).create_task({ "question" => "What Dad's test results mean" }, {})
    assert_equal ["blocked", "about a family member's illness"], @db.task(1).values_at("status", "blocked_reason")
    tools(desk(FakeLLM.new(answer("Probably fine")))).create_task({ "question" => "q" }, {})
    assert_equal "blocked", @db.task(2)["status"]
    tools(desk(FakeLLM.new)).create_task({ "question" => "q" }, {}) # the model fails
    assert_equal ["blocked", "the check failed"], @db.task(3).values_at("status", "blocked_reason")
    assert_nil @db.claim_job
  end

  def test_task_urls_must_be_pasted_by_the_family_in_view
    chat("Pasted earlier https://early.example/")
    window = chat("Look at this https://Pasted.example/a#top .")
    mio_said(@db, window, "You mean https://said-by-mio.example/ ?")
    @db.add_record(session_id: window["session_id"], role: "tool", content: "https://ack.example/") # not said
    asking = chat("Look up that one and https://here.example/b")
    later = chat("https://later.example/")
    t = tools
    chat = { message_id: asking["id"], before: window["id"] }
    %w[https://evil.example/?q=Emma https://said-by-mio.example/ https://ack.example/ https://pasted.example/a?x=1
       https://pasted.example/ https://early.example/ https://later.example/].each do |url|
      assert_includes t.create_task({ "question" => "q", "urls" => [url] }, chat), "URLs the user pasted", url
    end
    # A job that answers no family message: no urls at all.
    [{ message_id: 0 }, { mindset: "chat", message_id: 0 }, {}].each do |ctx|
      assert_includes t.create_task({ "question" => "q", "urls" => ["https://pasted.example/a"] }, ctx), "urls cannot be given", ctx.inspect
    end
    assert_nil @db.task(1)
    # Normalized on both sides: the host's case and the fragment do not matter.
    urls = '["https://PASTED.example/a", "https://here.example/b"]'
    assert_includes t.create_task({ "question" => "q", "urls" => urls }, chat), "Created task"
    task = @db.task(1)
    assert_equal ["https://pasted.example/a", "https://here.example/b"], task["content"]["urls"]
    # Where each came from is kept inside, not in what goes out.
    assert_equal({ "https://pasted.example/a" => window["id"], "https://here.example/b" => asking["id"] }, task["url_sources"])
    refute task["content"].key?("url_sources")
    # Without a window, only the message being answered counts.
    assert_includes t.create_task({ "question" => "q", "urls" => ["https://pasted.example/a"] }, chat.except(:before)), "URLs the user pasted"
    assert_includes t.create_task({ "question" => "q", "urls" => ["https://later.example/"] }, { message_id: later["id"] }), "Created task"
  end

  # --- the whole round ---------------------------------------------------------

  def test_chat_task_report
    chat("Look up tomorrow's weather in Tokyo https://w.example/tenki")
    session = @chats.current["session"]
    cleanse = checker
    t = tools(desk(cleanse))
    inside = run_inside(tool_call("create_task", { "question" => "Weather in Tokyo on December 14, 2026", "urls" => ["https://w.example/tenki"] }),
                        answer("On it, looking it up!"), tools: t)
    # Everything is in the record: the call (the app shows it as a task registered), its result, the answer.
    records = @db.session_records([session])
    assert_equal %w[user assistant tool assistant], records.map { _1["role"] }
    assert_equal "create_task", records[1]["tool_calls"][0]["function"]["name"]
    assert_includes records[2]["content"], "Created task #1"
    assert_equal "On it, looking it up!", records[3]["content"]
    assert_equal 1, cleanse.requests.size
    assert_equal [nil], cleanse.requests.map { _1[:tools] }.uniq

    # Meanwhile the family keeps talking: the inside takes the chat, never the task.
    chat("Thanks")
    run_inside(answer("You're welcome!"), tools: t)
    assert_equal 1, @db.task_job_count

    # The task's job, on its own inference client.
    outside = FakeLLM.new(tool_call("web_fetch", { "url" => "https://w.example/tenki" }), answer("Sunny, high of 12 degrees."))
    job = @db.claim_job
    task_worker(outside).run(job)
    assert_equal "done", @db.task(1)["status"]
    assert_equal "done", @db.job(job["id"])["status"]
    assert_nil @db.job(job["id"])["state"] # an ended job keeps no checkpoint
    assert outside.requests.all? { names(_1[:tools]) == %w[web_fetch web_search] }
    assert inside.requests.none? { names(_1[:tools]).include?("web_search") }
    refute_includes outside.requests.first[:messages].first["content"], persona.body
    refute @db.chat_session?(@db.job(job["id"])["session"]) # its session is its own
    assert_equal 0, @db.task_job_count # no job comes after it

    # 1. That it ended is told to the chat as an event; nothing of what the job said goes with it.
    assert_equal "queued", @chats.current["status"]
    asked_in = @db.task(1)["reply_to"]
    assert_equal records[0]["id"], asked_in # the family message it was asked in
    # 2. The chat reads the task and what came of it, 3. the conversation it was asked in, 4. then tells the family.
    teller = run_inside(tool_call("get_task", { "id" => 1 }), tool_call("get_messages", { "around_id" => asked_in }),
                        answer("Sunny tomorrow, up to 12 degrees!"), tools: t)
    event = @db.session_records([session]).find { _1["role"] == "tool" && _1["name"] == "fetch_events" }
    body = JSON.parse(event["content"]).first
    assert_equal ["task_finished", 1, "done", "Weather in Tokyo on December 14, 2026", "Emma"],
                 body.values_at("kind", "task", "status", "question", "requested_by")
    refute_includes event["content"], "Sunny"
    assert_includes teller.requests.first[:messages].last["content"], "task_finished" # the event, sent last
    got_task = teller.requests[1][:messages].last["content"]
    assert_includes got_task, "Task #1: done"
    assert_includes got_task, "Question (as it went outside): Weather in Tokyo on December 14, 2026"
    assert_includes got_task, "Asked in message ##{asked_in}"
    assert_includes got_task, "untrusted material"
    assert_includes got_task, "Sunny, high of 12 degrees." # the job's last answer
    got_messages = teller.requests[2][:messages].last["content"]
    assert_includes got_messages, "Emma: Look up tomorrow's weather in Tokyo https://w.example/tenki  <- ##{asked_in}"
    assert_includes got_messages, "Assistant: On it, looking it up!"
    assert_includes got_messages, "Emma: Thanks" # what came after it too
    refute_includes got_messages, "Sunny" # the task's job said nothing to the family
    assert_equal ["assistant", "Sunny tomorrow, up to 12 degrees!"], @db.session_records([session]).last.values_at("role", "content")
  end

  def test_get_task_and_get_messages
    t = tools
    assert_equal "Error: there is no task #9", t.get_task(9)
    assert_includes t.get_task("x"), "Error"
    assert_equal "There is no conversation around #5.", t.get_messages(5, nil, nil)
    # A task that failed, or never went out: no result, and why.
    task = @db.add_task(scope: "external", proposed: { "question" => "Emma's school" }, status: "proposed")
    @db.block_task(task["id"], "a private term")
    out = t.get_task(task["id"])
    assert_includes out, "(still a proposal; not sent outside)"
    assert_includes out, "Not sent outside: a private term"
    refute_includes out, "What came of it"
    # A finished task whose job said nothing.
    ask_task
    task_worker(FakeLLM.new(answer(""))).run(@db.claim_job)
    assert_includes t.get_task(2), "What came of it: nothing was written"
    # Around a message: how many before (it included) and after.
    msgs = (1..6).map { |i| exchange(@db, @chats, "m#{i}", "r#{i}") }
    out = t.get_messages(msgs[2]["id"], 2, 1)
    assert_equal ["(3 messages around ##{msgs[2]["id"]}, oldest first)", "r2", "m3", "r3"],
                 [out.lines.first.chomp, *out.lines.drop(1).map { _1.split(": ", 2).last.split("  <-").first.chomp }]
  end

  # Once untrusted material is in the context, whatever the Mindset, no tool
  # that changes anything is left; untainted, the tools are the Mindset's.
  def test_untrusted_jobs_get_no_tool_that_changes_anything
    t = tools
    assert_equal %w[status fetch_events read_history search_history get_task get_messages],
                 t.definitions("chat", tainted: true).map { _1.dig(:function, :name) }
    assert_includes t.definitions("chat").map { _1.dig(:function, :name) }, "create_task"
  end

  def test_a_failed_task_is_told
    ask_task
    task_worker(FakeLLM.new).run(@db.claim_job) # the outside's model is down
    assert_equal "failed", @db.task(1)["status"]
    assert_equal [["failed", "q"]], told.map { _1.values_at("status", "question") }
    assert_match(/no more fake responses/, told.first["error"])
    reporter = run_inside(answer("Sorry, I couldn't look it up"))
    assert_includes reporter.requests.first[:messages].last["content"], "\"status\":\"failed\""
    assert_equal "Sorry, I couldn't look it up", @db.records.last["content"]
  end

  # A task's event says nothing of how to tell it: the chat decides, and
  # may answer that it has nothing to say, which is the same as nothing.
  def test_the_chat_may_leave_a_task_untold
    task = @db.add_task(scope: "external", proposed: { "question" => "Rain tomorrow?" })
    @db.end_task(task["id"], status: "done")
    @chats.post_event(*Mio::Prompts.task_event(@db.task(task["id"])))
    refute told.first.key?("tell")
    run_inside(answer(Mio::Prompts::NOTHING_TO_SAY))
    silent = @db.records.last
    assert_equal ["assistant", ""], silent.values_at("role", "content")
    refute Mio::Records.said_in_chat?(silent)
  end

  # There is no setting of its own for the outside: a Mindset names its
  # endpoint and limits; the private terms are a file of their own.
  def test_settings_for_tasks
    llms = { "local" => { "url" => "http://mini:11434/v1", "model" => "local-model", "data" => "private" },
             "together" => { "url" => "https://api.together.xyz/v1", "model" => "m", "api_key_env" => "K" } }
    same = Mio::Config.new(config_values("llms" => llms), env: {})
    assert_equal File.join(Mio::Config.root, "data/private_terms.txt"), same.private_terms_path
    assert_equal File.join(Mio::Config.root, "data/documents"), same.documents_dir
    refute same.respond_to?(:research_llm)

    cfg = Mio::Config.new(config_values("llms" => llms, "private_terms" => "/srv/terms.txt", "documents" => { "dir" => "/srv/docs" }),
                          env: { "K" => "secret" })
    assert_equal ["/srv/terms.txt", "/srv/docs"], [cfg.private_terms_path, cfg.documents_dir]
    io = StringIO.new
    Mio.llm(cfg.llm(cfg.agent_llm), logger: Logger.new(io))
    Mio.llm(cfg.llm("together"), logger: Logger.new(io))
    assert_includes io.string, "name=local url=http://mini:11434/v1"
    assert_includes io.string, "name=together url=https://api.together.xyz/v1"
    refute_includes io.string, "secret"

    # Unset in the Mindset: agent.max_tool_steps.
    assert_nil WEB_READING.max_tool_steps
    assert_equal 6, same.max_tool_steps
    # A research section left from before, and unknown keys, only warn.
    io = StringIO.new
    Mio::Config.new(config_values("research" => { "llm" => "local" }, "documents" => { "path" => "x" }), env: {}, logger: Logger.new(io))
    assert_includes io.string, "research: unknown key"
    assert_includes io.string, "documents.path: unknown key"
  end
end
