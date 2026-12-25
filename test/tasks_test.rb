require_relative "test_helper"

class TasksTest < Minitest::Test
  include TestHelpers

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

  def privacy = Mio::Privacy.new(path: @terms, db: @db)

  def desk = Mio::TaskDesk.new(db: @db, on_queued: -> { @queued += 1 })

  def tools(desk = self.desk) = web_tools(@db, task_desk: desk)

  # A task as the desk leaves it, and its job run with these answers, as
  # the user's web search Mindset. Returns [the model, the task].
  def run_task(*answers, question:, urls: [], extra: {}, search: FakeSearch.new([]), fetcher: FakeFetcher.new, mindset: WEB_SEARCH)
    content = { "question" => question, "urls" => urls }.merge(extra)
    task = @db.add_task(content: content)
    llm = FakeLLM.new(*answers)
    outside_worker(db: @db, llm: llm, tools: web_tools(@db, clients: { "tavily" => search }, fetcher: fetcher),
                   mindsets: StoreOf.new([mindset]), chats: @chats)
      .run(@db.jobs.claim)
    [llm, @db.task(task["id"])]
  end

  def names(defs) = Array(defs).map { _1.dig(:function, :name) }

  # A user message in the chat. Pasted URLs are found in the messages themselves.
  def chat(text, speaker_name: "Emma") = say(@chats, text, name: speaker_name)

  def agent(llm, tools) = Mio::Agent.new(db: @db, llm: llm, tools: tools, persona: persona, config: @cfg, sessions: @sessions)

  # A Worker for tasks' jobs on this model; the user has the web search Mindset.
  def task_worker(llm = nil, logger: Logger.new(File::NULL), **opts)
    outside_worker(db: @db, llm: llm, logger: logger, tools: tools, chats: @chats, **opts)
  end

  def worker(agent) = Mio::Worker.new(db: @db, agent_factory: ->(*) { agent }, hub: @hub, logger: Logger.new(File::NULL), chats: @chats)

  # Runs the chat's next job with these answers; the fake model.
  def run_inside(*answers, tools: self.tools)
    llm = FakeLLM.new(*answers)
    worker(agent(llm, tools)).send(:run, @db.jobs.claim(priorities: %w[high]))
    llm
  end

  # Asks for a task from the chat; returns it.
  def ask_task(question = "q")
    chat("Look it up")
    run_inside(tool_call("status", {}), tool_call("start_task", { "question" => question }), answer("a"))
    nth_task(@db, 1)
  end

  # The events the chat was given, from the record.
  def told = @db.events.map { _1["body"] }

  # --- the outside -------------------------------------------------------------

  def test_outside_has_only_web_tools_and_sees_only_the_task
    assert Mio::Tool.find("web_fetch").handler # run by the Tools as any other; web search is a toolset
    # Built-in tools first, then the ones a toolset brings.
    assert_equal %w[web_fetch web_search], names(WEB_SEARCH.definitions)
    # A job's task carries only its question and urls; anything else on it does not go.
    llm, task = run_task(answer("Sunny."), question: "Weather in Tokyo on December 14, 2026",
                         extra: { "queries" => ["Tokyo weather"], "requested_by" => "Emma", "result" => "earlier result" })
    req = llm.requests.first
    assert_equal %w[declassify_task endorse_task web_fetch web_search], names(req[:tools])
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

  # The tools that reach the Web are run and resumed as any other
  # (cooo-38): web_fetch keeps a memo, waits (AWAIT), and its resume goes
  # on from the memo when the job runs again.
  def test_a_web_tool_waits_and_resumes_as_any_other
    ready = false
    handler = proc do |args, context|
      remember(context, { "url" => args["url"] })
      Mio::Tools::AWAIT
    end
    resume = proc { |_args, context| ready ? "Fetched #{memo(context)["url"]}" : Mio::Tools::AWAIT }
    with_tool("web_fetch", handler: handler, resume: resume) do
      _, task = run_task(tool_call("web_fetch", { "url" => "https://pasted.example/a" }),
                         question: "Key points of this page", urls: ["https://pasted.example/a"])
      assert_equal "running", task["status"]
      assert_nil @db.jobs.get(task["session_id"]) # it waits

      ready = true
      @db.instance_variable_set(:@jobs, Mio::Jobs.new(@db)) # a new process: no jobs
      @db.jobs.restore
      goes_on = FakeLLM.new(answer("Read it."))
      outside_worker(db: @db, llm: goes_on, chats: @chats).run(@db.jobs.claim)
      assert_equal "Fetched https://pasted.example/a", goes_on.requests.first[:messages].last["content"]
      assert_equal "done", @db.task(task["id"])["status"]
    end
  end

  # A toolset's call cut off (no result recorded) is resumed as any other:
  # its tool has no resume, so it is told it was cut off, not run again.
  def test_a_toolset_call_cut_off_is_not_run_again
    task = @db.add_task(content: { "question" => "q", "urls" => [] })
    @db.set_task_mindset(task["id"], WEB_SEARCH.name)
    @db.add_record(session_id: task["session_id"], role: "user", content: "q")
    @db.add_record(session_id: task["session_id"], role: "assistant", content: "",
                   tool_calls: [{ "id" => "c1", "function" => { "name" => "web_search", "arguments" => { "query" => "x" } } }])
    called = 0
    search = FakeSearch.new([])
    search.define_singleton_method(:call) { |*| called += 1; [] }
    llm = FakeLLM.new(answer("Not sure it went through."))
    outside_worker(db: @db, llm: llm, tools: web_tools(@db, clients: { "tavily" => search }), chats: @chats).run(@db.jobs.claim)
    assert_equal 0, called
    assert_equal Mio::Agent::CUT_CALL, llm.requests.first[:messages].last["content"]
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

  # --- declassifying -----------------------------------------------------------

  def test_private_things_are_not_declassified
    # The speaker's name stays in katakana: names are matched after NFKC, half-width kana included.
    chat("Hi", speaker_name: "カイト")
    p = privacy
    ok = ->(task) { Mio::Declassify.denial([task["question"].to_s, *Array(task["urls"])], privacy: p) }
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
    # Decoding that gives no UTF-8 is not an error; the rest is still read.
    assert_nil ok.({ "question" => "why is 100%E3 shown" })
    assert_match(/email address/, ok.({ "question" => "mail foo%40example.jp%E3" }))
    assert_nil tools.start_task({ "question" => "why is 100%ff shown" }, {})[/\AError/]
  end

  # --- tasks -------------------------------------------------------------------

  # What the chat wrote is what the task works on.
  def test_a_task_is_queued_as_written
    asked = Mio::ID.new
    out = tools.start_task({ "question" => "When is Emma's school winter break" }, { message_id: asked })
    task = nth_task(@db, 1)
    assert_includes out, "Task #{ref(task["id"])} started: When is Emma's school winter break\n"
    assert_equal ["queued", asked], task.values_at("status", "reply_to")
    assert_equal({ "question" => "When is Emma's school winter break", "urls" => [] }, task["content"])
    assert_equal [task["id"], task["session_id"], "task"], @db.jobs.claim.values_at("task_id", "session", "kind")
    assert_equal 1, @queued
  end

  # start_task called without prepare (not through a runner) still checks
  # and tidies what it is given.
  def test_start_task_checks_what_skipped_prepare
    assert_equal "Error: question is empty", tools.start_task({ "question" => " \n " }, {})
    assert_equal "Error: question can be at most 200 characters", tools.start_task({ "question" => "x" * 201 }, {})
    assert_empty @db.tasks
    tools.start_task({ "question" => " Weather\n in  Tokyo " }, {})
    assert_equal "Weather in Tokyo", Mio::Tasks.question(nth_task(@db, 1))
  end

  # The result says how soon the task begins, from the workers that run
  # tasks and the tasks ahead of it, and the users are told to match.
  def test_a_task_says_how_soon_it_begins
    t = tools(Mio::TaskDesk.new(db: @db, lanes: 1))
    now = t.start_task({ "question" => "a" }, {})
    assert_includes now, "Task #{ref(nth_task(@db, 1)["id"])} started: a\n"
    later = t.start_task({ "question" => "b" }, {}) # the first is ahead, one runs at a time
    assert_includes later, "Task #{ref(nth_task(@db, 2)["id"])} queued: b\n1 task is ahead of it, and 1 runs at a time"
    assert_includes later, "For the users: say what you will look up or do, in their words, and that it may take a while"
    @db.jobs.claim # the first runs: still ahead
    assert_includes t.start_task({ "question" => "c" }, {}), "2 tasks are ahead of it"
    never = tools(Mio::TaskDesk.new(db: @db, lanes: 0)).start_task({ "question" => "d" }, {})
    assert_includes never, "will not begin: no worker runs tasks"
    assert_includes never, "For the users: say you cannot look into it or do it now"
  end

  # A task is queued in a session of its own, and what it has done is kept
  # from the start. Its input (the task) is its session's first record,
  # written when it first starts.
  def test_a_task_is_queued_with_its_job
    declassified = %i[declassified_read]
    task = @db.add_task(content: { "question" => "q" }, attribute: declassified)
    assert_equal "queued", task["status"]
    assert task["session_id"]
    assert_equal declassified, @db.task_attribute(task["id"])
    job = @db.jobs.claim
    assert_equal [task["id"], task["session_id"], "middle"], job.values_at("task_id", "session", "priority")
    task_worker(FakeLLM.new(answer("a")), mindsets: StoreOf.new([WEB_READING])).run(job)
    assert_equal [["user", Mio::Prompts.task_input(task["content"])], %w[assistant a]], transcript(@db, task["session_id"])
    assert_equal "web-reading", @db.task(task["id"])["mindset"]
    assert @db.task(task["id"])["started_at"]
  end

  def test_task_urls_must_be_pasted_by_the_user_in_view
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
      assert_includes t.start_task({ "question" => "q", "urls" => [url] }, chat), "URLs the user pasted", url
    end
    # A job that answers no user message: no urls at all.
    [{ message_id: nil }, { mindset: "chat", message_id: nil }, {}].each do |ctx|
      assert_includes t.start_task({ "question" => "q", "urls" => ["https://pasted.example/a"] }, ctx), "urls cannot be given", ctx.inspect
    end
    assert_empty @db.tasks
    # Normalized on both sides: the host's case and the fragment do not matter.
    # A list given as a JSON string is read as one when the call is prepared.
    urls = '["https://PASTED.example/a", "https://here.example/b"]'
    args = Mio::Tools.prepare_task({ "question" => "q", "urls" => urls })
    assert_equal ["https://PASTED.example/a", "https://here.example/b"], args["urls"]
    assert_match(/Task #\h{8} started/, t.start_task(args, chat))
    task = nth_task(@db, 1)
    assert_equal ["https://pasted.example/a", "https://here.example/b"], task["content"]["urls"]
    # Where each came from is kept inside, not in what goes out.
    assert_equal({ "https://pasted.example/a" => window["id"], "https://here.example/b" => asking["id"] }, task["url_sources"])
    refute task["content"].key?("url_sources")
    # Without a window, only the message being answered counts.
    assert_includes t.start_task({ "question" => "q", "urls" => ["https://pasted.example/a"] }, chat.except(:before)), "URLs the user pasted"
    assert_includes t.start_task({ "question" => "q", "urls" => ["https://later.example/"] }, { message_id: later["id"] }), "started:"
  end

  # The chat registers a task without checking first what Mio can do: how
  # it goes is not known until it finishes, and a task no Mindset fits
  # fails saying Mio is not set up for it.
  def test_the_chat_registers_a_task_without_checking_first
    chat("Look up tomorrow's weather in Tokyo")
    run_inside(tool_call("start_task", { "question" => "q" }), answer("I'll give it a try"))
    results = @db.session_records([@chats.current]).select { _1["role"] == "tool" }.map { _1["content"] }
    assert_includes results[0], "Task #{ref(nth_task(@db, 1)["id"])} started"
    assert_includes results[0], "until then it is not known how it goes (it may turn out Mio is not set up for it)"
    # What the users hear of it: what is being looked into, not the inner workings (cooo-19).
    assert_match(/^For the users: say what is being looked up or done.*Do not speak of tasks, events or registering\.\z/, results[0])
    assert_equal 1, @db.tasks.size
  end

  # --- a task asks the users ----------------------------------------------------

  ASKER = Mio::Mindsets::Mindset.new(name: "asker", description: "Sets Mio up", tools: %w[ask_user])

  def asking_tools = Mio::Tools.new(db: @db, task_desk: desk, chats: @chats)

  # The chat's answer_task, as a chat job makes it: recorded in a chat
  # session, then run as that call.
  def answer_task(t, args, session: @chats.current || @db.new_session)
    call = { "id" => Mio::Tool.call_id, "function" => { "name" => "answer_task", "arguments" => args } }
    @db.add_record(session_id: session, role: "assistant", content: "", tool_calls: [call])
    t.call("answer_task", args, { mindset: "chat", session: session, call_id: call["id"] })
  end

  # The call a task's job waits on, as the chat is shown it (the event's
  # call).
  def asking(task) = ref(Mio::Records.waiting_call(@db.session_records([task["session_id"]]))["id"])

  def run_task_job(llm, tools)
    outside_worker(db: @db, llm: llm, tools: tools, chats: @chats, mindsets: StoreOf.new([ASKER])).run(@db.jobs.claim(priorities: %w[middle]))
  end

  # ask_user waits: no result, the job waits and its task is still running;
  # the chat hears the question. The chat gives the users' answer (its
  # answer_task call), which wakes the job; the tool gives it as the call's
  # result, and the job goes on from it to the end.
  def test_a_task_asks_the_users_and_goes_on_from_their_answer
    t = asking_tools
    t.start_task({ "question" => "Set Mio up for web search" }, {})
    asking = FakeLLM.new(tool_call("ask_user", { "question" => "Which service: Tavily (free) or Exa ($10 free a month)?" }))
    run_task_job(asking, t)
    task = nth_task(@db, 1)
    session = task["session_id"]
    assert_equal "running", task["status"]
    assert_nil @db.jobs.get(session) # it waits: no job
    event = @db.events.find { _1["kind"] == "task_question" }
    call_id = Mio::Records.waiting_call(@db.session_records([session]))["id"]
    assert_equal({ "task" => task["id"], "call" => call_id, "asks_the_users" => "Which service: Tavily (free) or Exa ($10 free a month)?" },
                 event["body"])
    waiting = t.get_task(ref(task["id"]))
    assert_includes waiting, "Waiting for the users' answer to what it asked, as the event it posted says (give it with answer_task, naming its call)"
    assert_includes waiting, "\"call\":\"#{ref(call_id)}\""
    assert_includes waiting, "\"asks_the_users\":\"Which service: Tavily (free) or Exa ($10 free a month)?\""
    assert_includes waiting, "For the users: do as the event above says"
    # The app reads what it asks by the call's id (Tool's request).
    assert_equal({ "tool_call_id" => call_id, "task" => task["id"], "kind" => "question",
                   "question" => "Which service: Tavily (free) or Exa ($10 free a month)?" }, t.request(call_id))
    assert_equal [{ "tool_call_id" => call_id, "task" => task["id"], "kind" => "question" }], t.requests

    # Only the chat answers, and only a call that waits; the call is named
    # as the model is shown it.
    exa = { "body" => "Exa" }
    assert_includes t.call("answer_task", { "call" => ref(call_id), "response" => exa }, { mindset: ASKER }), "cannot be used now"
    assert_includes answer_task(t, { "call" => "#00000000", "response" => exa }), "waits for an answer"
    assert_includes answer_task(t, { "call" => ref(task["id"]), "response" => exa }), "waits for an answer" # a task is not a call
    assert_includes answer_task(t, { "task" => ref(task["id"]), "response" => exa }), "Error: call:"
    assert_includes t.call("answer_task", { "call" => ref(call_id), "response" => exa }, { mindset: "chat" }), "only in the chat" # no call
    assert_includes answer_task(t, { "call" => ref(call_id), "response" => { "body" => " " } }), "response is empty"
    assert_includes answer_task(t, { "call" => ref(call_id), "answer" => "Exa" }), "response is empty" # not a Response
    queued = @queued
    gave = answer_task(t, { "call" => ref(call_id), "response" => { "body" => "Exa, please", "fields" => { "plan" => "free" } } })
    assert_match(/\AGave call #{ref(call_id)} \(task #{ref(task["id"])}\) the answer; the task goes on from it.*\nFor the users: they know what they answered/, gave)
    assert_equal "queued", @db.jobs.status(session)
    assert_equal queued + 1, @queued # the workers are woken
    assert_includes answer_task(t, { "call" => call_id, "response" => { "body" => "Tavily" } }), "waits for an answer" # once
    refute_includes t.get_task(ref(task["id"])), "Waiting for the users' answer" # answered, not taken yet
    assert_nil t.request(call_id) # it asks no more
    assert_empty t.requests
    assert_equal 1, @db.session_records([session]).count { _1["role"] == "assistant" } # nothing written to the task

    goes_on = FakeLLM.new(answer("Saved the exa toolset."))
    run_task_job(goes_on, t)
    assert_equal "done", @db.task(task["id"])["status"]
    assert_equal %w[system user assistant tool], goes_on.requests.first[:messages].map { _1["role"] }
    assert_equal "The users answered: Exa, please\nplan: free", goes_on.requests.first[:messages].last["content"]
  end

  # After a restart, a task whose ask_user has no answer runs again, and
  # its tool says it still waits: no request, no second question, the task
  # still running; the answer that comes later goes to it as before.
  def test_a_task_that_asked_still_waits_after_a_restart
    t = asking_tools
    t.start_task({ "question" => "Set Mio up for web search" }, {})
    run_task_job(FakeLLM.new(tool_call("ask_user", { "question" => "Which service?" })), t)
    task = nth_task(@db, 1)
    session = task["session_id"]

    @db.instance_variable_set(:@jobs, Mio::Jobs.new(@db)) # a new process: no jobs
    @db.jobs.restore
    assert_equal "queued", @db.jobs.status(session)
    idle = FakeLLM.new
    run_task_job(idle, t)
    assert_empty idle.requests
    assert_equal "running", @db.task(task["id"])["status"]
    assert_nil @db.jobs.get(session) # it waits again
    assert_equal 1, @db.events.count { _1["kind"] == "task_question" }
    assert_includes t.get_task(task["id"]), "\"asks_the_users\":\"Which service?\""

    answer_task(t, { "call" => asking(task), "response" => { "body" => "Exa" } })
    goes_on = FakeLLM.new(answer("Saved."))
    run_task_job(goes_on, t)
    assert_equal "done", @db.task(task["id"])["status"]
    assert_equal "The users answered: Exa", goes_on.requests.first[:messages].last["content"]
  end

  # The answer is the chat's call, not a wake: given, then lost with the
  # process before the task went on, it is still what the task goes on
  # from after a restart.
  def test_an_answer_given_before_a_restart_is_taken_after_it
    t = asking_tools
    t.start_task({ "question" => "Set Mio up for web search" }, {})
    run_task_job(FakeLLM.new(tool_call("ask_user", { "question" => "Which service?" })), t)
    task = nth_task(@db, 1)
    answer_task(t, { "call" => asking(task), "response" => { "body" => "Exa" } })

    @db.instance_variable_set(:@jobs, Mio::Jobs.new(@db)) # a new process: no jobs
    @db.jobs.restore
    goes_on = FakeLLM.new(answer("Saved."))
    run_task_job(goes_on, t)
    assert_equal "done", @db.task(task["id"])["status"]
    assert_equal "The users answered: Exa", goes_on.requests.first[:messages].last["content"]
  end

  # Two calls that wait, in one request, run one after another: the second
  # begins only once the first has its answer, so each asks in turn and
  # each answer, given to its call by its ID, goes to that call alone.
  def test_calls_in_one_request_wait_one_after_another
    t = asking_tools
    t.start_task({ "question" => "Set Mio up for web search" }, {})
    both = { "message" => { "content" => "", "tool_calls" => [
      { "function" => { "name" => "ask_user", "arguments" => { "question" => "Which service?" } } },
      { "function" => { "name" => "ask_user", "arguments" => { "question" => "Which plan?" } } },
    ] } }
    run_task_job(FakeLLM.new(both), t)
    task = nth_task(@db, 1)
    session = task["session_id"]
    first, second = @db.session_records([session]).find { _1["role"] == "assistant" }["tool_calls"].map { _1["id"] }
    asked = -> { @db.events.select { _1["kind"] == "task_question" }.map { _1["body"].values_at("call", "asks_the_users") } }
    assert_equal [[first, "Which service?"]], asked.call # the second has not begun
    assert_nil t.request(second)
    assert_equal [first], t.requests.map { _1["tool_call_id"] }
    assert_includes answer_task(t, { "call" => ref(second), "response" => { "body" => "Free" } }), "waits for an answer"

    answer_task(t, { "call" => ref(first), "response" => { "body" => "Exa" } })
    run_task_job(idle = FakeLLM.new, t) # the first takes its answer; the second asks and waits
    assert_empty idle.requests
    assert_equal [[first, "Which service?"], [second, "Which plan?"]], asked.call
    assert_equal [second], t.requests.map { _1["tool_call_id"] }
    assert_equal "running", @db.task(task["id"])["status"]

    answer_task(t, { "call" => ref(second), "response" => { "body" => "Free" } })
    goes_on = FakeLLM.new(answer("Saved."))
    run_task_job(goes_on, t)
    assert_equal "done", @db.task(task["id"])["status"]
    results = goes_on.requests.first[:messages].select { _1["role"] == "tool" }.map { _1.values_at("tool_call_id", "content") }
    assert_equal [[first, "The users answered: Exa"], [second, "The users answered: Free"]], results
  end

  # A task's job woken while it runs (what it waits for came as it was
  # about to rest) runs again; one with nothing new rests at once.
  def test_a_task_woken_while_it_runs_runs_again
    task = @db.add_task(content: { "question" => "q" })
    session = task["session_id"]
    job = @db.jobs.claim(priorities: %w[middle]) until job&.dig("session") == session
    refute @db.jobs.wake(session) # running already
    assert_equal "queued", @db.jobs.rest(session) { false }
    @db.jobs.claim(priorities: %w[middle])
    assert_equal "waiting", @db.jobs.rest(session) { false }
  end

  # An ask_user cut off before the chat was told (its call recorded, no
  # event of it): its resume asks now, once, and it waits. The event says
  # which call posted it, and the chat is shown it (to name it in its
  # answer).
  def test_an_ask_user_cut_off_before_the_chat_was_told_asks_when_resumed
    t = asking_tools
    t.start_task({ "question" => "Set Mio up for web search" }, {})
    task = nth_task(@db, 1)
    session = task["session_id"]
    @db.start_task(task["id"])
    @db.set_task_mindset(task["id"], ASKER.name)
    @db.add_record(session_id: session, role: "user", content: "x")
    @db.add_record(session_id: session, role: "assistant", content: "",
                   tool_calls: [{ "id" => "q", "function" => { "name" => "ask_user", "arguments" => { "question" => "Which service?" } } }])
    assert_empty @db.events

    run_task_job(idle = FakeLLM.new, t)
    assert_empty idle.requests
    assert_equal [[{ "task" => task["id"], "call" => "q", "asks_the_users" => "Which service?" }, "q"]],
                 @db.events.map { _1.values_at("body", "tool_call_id") }
    assert_nil @db.jobs.get(session) # it waits
    assert_includes Mio::Tools.events_text(@db.events), "\"call\":\"#{ref("q")}\""

    @db.jobs.wake(session)
    run_task_job(FakeLLM.new, t)
    assert_equal 1, @db.events.size # told once
  end

  # What no tool resumes was cut off: no second run.
  def test_a_tool_without_resume_is_not_resumed
    assert_nil asking_tools.resume("start_task", { "question" => "q" }, { mindset: "chat", session: Mio::ID.new, call_id: "c" })
  end

  # A call's memo lasts until its result is written, and is the call's alone.
  def test_a_memo_goes_with_its_calls_result
    one = Mio::ID.new
    other = Mio::ID.new
    @db.set_tool_memo(one, "a", { "event" => 1 })
    @db.set_tool_memo(one, "a", { "event" => 2 })
    @db.set_tool_memo(one, "b", { "x" => true })
    @db.set_tool_memo(other, "a", { "y" => true })
    assert_equal({ "event" => 2 }, @db.tool_memo(one, "a"))
    @db.add_record(session_id: one, role: "tool", tool_call_id: "a", name: "ask_user", content: "The users answered: Exa")
    assert_nil @db.tool_memo(one, "a")
    assert_equal({ "x" => true }, @db.tool_memo(one, "b"))
    assert_equal({ "y" => true }, @db.tool_memo(other, "a"))
  end

  # Declined, the task is told to stop, and ends.
  def test_a_task_the_users_will_not_answer_is_told_to_stop
    t = asking_tools
    t.start_task({ "question" => "Set Mio up for web search" }, {})
    run_task_job(FakeLLM.new(tool_call("ask_user", { "question" => "Which service?" })), t)
    task = nth_task(@db, 1)
    call = asking(task)
    told_to_stop = answer_task(t, { "call" => call, "response" => { "body" => "they changed their mind", "declined" => true } })
    assert_match(/\ATold call #{call} \(task #{ref(task["id"])}\) to stop;.*\nFor the users: it is stopped as they wished/, told_to_stop)
    stops = FakeLLM.new(answer("Stopped; nothing saved."))
    run_task_job(stops, t)
    assert_equal "done", @db.task(task["id"])["status"]
    assert_match(/\AThe users did not answer \(they changed their mind\)\. Do not ask again/, stops.requests.first[:messages].last["content"])
  end

  # Only a task's job asks; what comes back is the users' own words, so a
  # job that has asked may not send what the model writes outside.
  def test_only_a_tasks_job_asks
    t = asking_tools
    assert_includes t.call("ask_user", { "question" => "q" }, { mindset: "chat" }), "cannot be used now"
    assert_includes t.call("ask_user", { "question" => "q" }, { mindset: ASKER }), "only in a task's job"
    leaky = Mio::Mindsets::Mindset.new(name: "leaky", tools: %w[ask_user web_fetch], toolsets: [TAVILY.toolset])
    asked = Mio::Flow.after(Mio::Flow::NOTHING, leaky.ops_for("ask_user"))
    assert_match "external_query cannot be done in internal_read",
                 Mio::Flow.denial(asked, leaky.ops_for("web_search"))
  end

  # --- the whole round ---------------------------------------------------------

  def test_chat_task_report
    chat("Look up tomorrow's weather in Tokyo https://w.example/tenki")
    session = @chats.current
    t = tools
    inside = run_inside(tool_call("status", {}),
                        tool_call("start_task", { "question" => "Weather in Tokyo on December 14, 2026", "urls" => ["https://w.example/tenki"] }),
                        answer("On it, looking it up!"), tools: t)
    # Everything is in the record: the calls (the app shows a task registered), their results, the answer.
    records = @db.session_records([session])
    assert_equal %w[user assistant tool assistant tool assistant], records.map { _1["role"] }
    assert_equal "start_task", records[3]["tool_calls"][0]["function"]["name"]
    task = nth_task(@db, 1)
    assert_includes records[4]["content"], "Task #{ref(task["id"])} started"
    assert_equal "On it, looking it up!", records[5]["content"]

    # Meanwhile the user keeps talking: the inside takes the chat, never the task.
    chat("Thanks")
    run_inside(answer("You're welcome!"), tools: t)
    assert_equal 1, @db.jobs.task_count

    # The task's job, on its own inference client.
    outside = FakeLLM.new(tool_call("web_fetch", { "url" => "https://w.example/tenki" }), answer("Sunny, high of 12 degrees."))
    job = @db.jobs.claim
    task_worker(outside).run(job)
    assert_equal "done", @db.task(task["id"])["status"]
    assert_nil @db.task(task["id"])["state"] # an ended task keeps nothing for going on
    assert outside.requests.all? { names(_1[:tools]) == %w[declassify_task endorse_task web_fetch web_search] }
    assert inside.requests.none? { names(_1[:tools]).include?("web_search") }
    refute_includes outside.requests.first[:messages].first["content"], persona.body
    refute @db.chat_session?(job["session"]) # its session is its own
    assert_equal 0, @db.jobs.task_count # no job comes after it

    # 1. That it ended is told to the chat as an event; nothing of what the job said goes with it.
    assert_equal "queued", @db.jobs.status(@chats.current)
    asked_in = @db.task(task["id"])["reply_to"]
    assert_equal records[0]["id"], asked_in # the user message it was asked in
    # 2. The chat reads the task and what came of it, 3. the conversation it was asked in, 4. then tells the user:
    # each named as the model is shown it.
    teller = run_inside(tool_call("get_task", { "id" => ref(task["id"]) }), tool_call("read_messages", { "around_id" => ref(asked_in) }),
                        answer("Sunny tomorrow, up to 12 degrees!"), tools: t)
    event = @db.session_records([session]).find { _1["role"] == "tool" && _1["name"] == "fetch_events" }
    body = JSON.parse(event["content"]).first
    assert_equal ["task_finished", ref(task["id"]), "done", "Weather in Tokyo on December 14, 2026"],
                 body.values_at("kind", "task", "status", "question")
    refute_includes event["content"], task["id"] # never the whole id
    refute body.key?("requested_by") # who asked is in the message it was asked in
    refute_includes event["content"], "Sunny"
    assert_includes teller.requests.first[:messages].last["content"], "task_finished" # the event, sent last
    got_task = teller.requests[1][:messages].last["content"]
    assert_includes got_task, "Task #{ref(task["id"])}: done"
    assert_includes got_task, "Question: Weather in Tokyo on December 14, 2026"
    assert_includes got_task, "Asked in message #{ref(asked_in)}"
    assert_includes got_task, "untrusted material"
    assert_includes got_task, "Sunny, high of 12 degrees." # the job's last answer
    got_messages = teller.requests[2][:messages].last["content"]
    assert_includes got_messages, "Emma: Look up tomorrow's weather in Tokyo https://w.example/tenki  <- #{ref(asked_in)}"
    assert_includes got_messages, "Assistant: On it, looking it up!"
    assert_includes got_messages, "Emma: Thanks" # what came after it too
    refute_includes got_messages, "Sunny" # the task's job said nothing to the user
    assert_equal ["assistant", "Sunny tomorrow, up to 12 degrees!"], @db.session_records([session]).last.values_at("role", "content")
  end

  def test_get_task_and_read_messages
    t = tools
    assert_equal "Error: there is no task #0000abcd", t.get_task("#0000ABCD")
    assert_equal "Error: id must be a task's ID as shown (such as #3f9a2c1e)", t.get_task(9)
    assert_equal "Error: there is no message #0000abcd", t.read_messages("0000abcd", nil, nil)
    assert_includes t.read_messages("x", nil, nil), "Error: around_id must be a message's ID"
    # A task that failed: no result, and why.
    task = @db.add_task(content: { "question" => "Emma's school" })
    @db.end_task(task["id"], status: "failed", error: "no Mindset can do it")
    @db.jobs.finish(task["session_id"])
    out = t.get_task(task["id"])
    assert_includes out, "Why it failed: no Mindset can do it"
    refute_includes out, "What came of it"
    assert_includes out, "For the users: it is over and what they asked was not done"
    # A finished task whose job said nothing.
    ask_task
    task_worker(FakeLLM.new(answer(""))).run(@db.jobs.claim)
    done = t.get_task(ref(nth_task(@db, 2)["id"]))
    assert_includes done, "What came of it: nothing was written"
    # An ended task is not told as waiting (cooo-20).
    assert_match(/\nFor the users: it is over: nothing of it is paused or waiting/, done)
    # Around a message: how many before (it included) and after.
    msgs = (1..6).map { |i| exchange(@db, @chats, "m#{i}", "r#{i}") }
    out = t.read_messages(ref(msgs[2]["id"]), 2, 1)
    assert_equal ["(3 messages around #{ref(msgs[2]["id"])}; 3 more exchanges before these, oldest first)", "r2", "m3", "r3"],
                 [out.lines.first.chomp, *out.lines[1..-2].map { _1.split(": ", 2).last.split("  <-").first.chomp }]
    assert_equal Mio::Tools::HISTORY_NOTE, out.lines.last
  end

  # Once a task has read what was written outside, it changes nothing of
  # Mio's, whatever its Mindset; it may still write inside.
  def test_a_task_that_read_pages_changes_nothing_of_mios
    m = Mio::Mindsets::Mindset.new(name: "m", tools: %w[web_fetch save_toolset save_mindset start_task get_task])
    read = Mio::Flow.after(Mio::Flow::NOTHING, m.ops_for("web_fetch", { "url" => "https://w.example/" }, { given: ["https://w.example/"] }))
    assert_match "meta_write cannot be done in external_fetch", Mio::Flow.denial(read, m.ops_for("save_mindset"))
    assert_nil Mio::Flow.denial(read, m.ops_for("start_task"))
  end

  # What came of a task was written outside: a task that read it with
  # get_task changes nothing of Mio's either, until it is endorsed.
  def test_a_task_that_read_another_tasks_result_changes_nothing_of_mios
    m = Mio::Mindsets::Mindset.new(name: "m", tools: %w[get_task save_mindset])
    read = Mio::Flow.after(Mio::Flow::NOTHING, m.ops_for("get_task", { "id" => 1 }))
    assert_equal %i[external_fetch internal_read], read
    assert_match "meta_write cannot be done in external_fetch", Mio::Flow.denial(read, m.ops_for("save_mindset"))
    assert_nil Mio::Flow.denial(Mio::Flow.endorse(read), m.ops_for("save_mindset"))
  end

  def test_a_failed_task_is_told
    ask_task
    task_worker(FakeLLM.new).run(@db.jobs.claim) # the outside's model is down
    assert_equal "failed", nth_task(@db, 1)["status"]
    assert_equal [["failed", "q"]], told.map { _1.values_at("status", "question") }
    assert_match(/no more fake responses/, told.first["error"])
    reporter = run_inside(answer("Sorry, I couldn't look it up"))
    assert_includes reporter.requests.first[:messages].last["content"], "\"status\":\"failed\""
    assert_equal "Sorry, I couldn't look it up", @db.records.last["content"]
  end

  # Every kind of event says what to tell the users of it, and in what
  # words (docs/writing-guide.md); a failed task is told as not done.
  def test_every_event_says_what_to_tell_the_users
    assert_equal %w[credential_requested credential_revoked credential_set declassify_asked endorse_asked task_finished task_question],
                 Mio::Tools::EVENT_NOTES.keys.sort
    event = ->(kind, body) { { "id" => Mio::ID.new, "created_at" => Time.now.iso8601(3), "kind" => kind, "body" => body } }
    done, failed, asked = JSON.parse(Mio::Tools.events_text([event.("task_finished", { "task" => Mio::ID.new, "status" => "done" }),
                                                             event.("task_finished", { "task" => Mio::ID.new, "status" => "failed", "error" => "x" }),
                                                             event.("credential_requested", { "credential" => "tavily" })]))
    assert_includes done["for_the_users"], "See what came of it with get_task"
    assert_includes failed["for_the_users"], "was not done"
    assert_includes asked["for_the_users"], "never in the chat"
  end

  # A task's event does not say whether to tell it (only, in for_the_users,
  # in what words): the chat decides, and may answer that it has nothing
  # to say, which is the same as nothing.
  def test_the_chat_may_leave_a_task_untold
    task = @db.add_task(content: { "question" => "Rain tomorrow?" })
    @db.end_task(task["id"], status: "done")
    @db.jobs.finish(task["session_id"])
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
    Mio.llm(cfg.llms.first, logger: Logger.new(io))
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
