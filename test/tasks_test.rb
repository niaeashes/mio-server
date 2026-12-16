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

  def tools(desk = self.desk) = Mio::Tools.new(db: @db, task_desk: desk)

  # A task as the desk leaves it (content: what was cleansed), and its job
  # run with these answers, as the user's web search Mindset. Returns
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

  # A user message in the chat. Pasted URLs are found in the messages themselves.
  def chat(text, speaker_name: "Emma") = say(@chats, text, name: speaker_name)

  def agent(llm, tools) = Mio::Agent.new(db: @db, llm: llm, tools: tools, persona: persona, config: @cfg, sessions: @sessions)

  # A Worker for tasks' jobs on this model; the user has the web search Mindset.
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
    run_inside(tool_call("status", {}), tool_call("start_task", { "question" => question }), answer("a"))
    @db.task(1)
  end

  # The events the chat was given, from the record.
  def told = @db.events.map { _1["body"] }

  # --- the outside -------------------------------------------------------------

  def test_outside_has_only_web_tools_and_sees_only_the_task
    assert_nil Mio::Tool.find("web_fetch").handler # run by WebTools; web search is a toolset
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
  end

  # --- tasks -------------------------------------------------------------------

  # Every task is internal for now: what the model wrote is what it works on.
  def test_a_task_is_internal_and_queued_as_written
    out = tools.start_task({ "question" => "When is Emma's school winter break" }, { message_id: 7 })
    assert_includes out, "Task #1 started: When is Emma's school winter break\n"
    task = @db.task(1)
    assert_equal ["queued", "internal", 7], task.values_at("status", "scope", "reply_to")
    assert_equal({ "question" => "When is Emma's school winter break", "urls" => [] }, task["content"])
    assert_equal({ "task_id" => 1 }, @db.claim_job["payload"])
    assert_equal 1, @queued
  end

  # The result says how soon the task begins, from the workers that run
  # tasks and the tasks ahead of it, and the users are told to match.
  def test_a_task_says_how_soon_it_begins
    t = tools(Mio::TaskDesk.new(db: @db, lanes: 1))
    now = t.start_task({ "question" => "a" }, {})
    assert_includes now, "Task #1 started: a\n"
    later = t.start_task({ "question" => "b" }, {}) # #1 is ahead, one runs at a time
    assert_includes later, "Task #2 queued: b\n1 task is ahead of it, and 1 runs at a time"
    assert_includes later, "For the users: say what you will look up or do, in their words, and that it may take a while"
    @db.claim_job # #1 runs: still ahead
    assert_includes t.start_task({ "question" => "c" }, {}), "2 tasks are ahead of it"
    never = tools(Mio::TaskDesk.new(db: @db, lanes: 0)).start_task({ "question" => "d" }, {})
    assert_includes never, "will not begin: no worker runs tasks"
    assert_includes never, "For the users: say you cannot look into it or do it now"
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
    [{ message_id: 0 }, { mindset: "chat", message_id: 0 }, {}].each do |ctx|
      assert_includes t.start_task({ "question" => "q", "urls" => ["https://pasted.example/a"] }, ctx), "urls cannot be given", ctx.inspect
    end
    assert_nil @db.task(1)
    # Normalized on both sides: the host's case and the fragment do not matter.
    urls = '["https://PASTED.example/a", "https://here.example/b"]'
    assert_includes t.start_task({ "question" => "q", "urls" => urls }, chat), "Task #1 started"
    task = @db.task(1)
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
    results = @db.session_records([@chats.current["session"]]).select { _1["role"] == "tool" }.map { _1["content"] }
    assert_includes results[0], "Task #1 started"
    assert_includes results[0], "until then it is not known how it goes (it may turn out Mio is not set up for it)"
    # What the users hear of it: what is being looked into, not the inner workings (cooo-19).
    assert_match(/^For the users: say what is being looked up or done.*Do not speak of tasks, events or registering\.\z/, results[0])
    assert_equal 1, @db.tasks.size
  end

  # --- a task asks the users ----------------------------------------------------

  ASKER = Mio::Mindsets::Mindset.new(name: "asker", description: "Sets Mio up", tools: %w[ask_user])

  def asking_tools = Mio::Tools.new(db: @db, task_desk: desk, chats: @chats)

  def run_task_job(llm, tools)
    outside_worker(db: @db, llm: llm, tools: tools, chats: @chats, mindsets: StoreOf.new([ASKER])).run(@db.claim_job)
  end

  # ask_user waits: no result, the job waits and its task is still running;
  # the chat hears the question. The chat gives the users' answer as the
  # call's result, and the job goes on from it to the end.
  def test_a_task_asks_the_users_and_goes_on_from_their_answer
    t = asking_tools
    t.start_task({ "question" => "Set Mio up for web search" }, {})
    asking = FakeLLM.new(tool_call("ask_user", { "question" => "Which service: Tavily (free) or Exa ($10 free a month)?" }))
    run_task_job(asking, t)
    job = @db.task_job(1)
    assert_equal %w[running waiting], [@db.task(1)["status"], job["status"]]
    event = @db.events.find { _1["kind"] == "task_question" }
    assert_equal({ "task" => 1, "asks_the_users" => "Which service: Tavily (free) or Exa ($10 free a month)?" }, event["body"])
    assert_includes t.get_task(1), "Waiting for the users' answer to: Which service: Tavily (free) or Exa ($10 free a month)?"

    # Only the chat answers, and only a task that waits.
    assert_includes t.call("answer_task", { "task" => 1, "answer" => "Exa" }, { mindset: ASKER }), "cannot be used now"
    assert_includes t.call("answer_task", { "task" => 2, "answer" => "Exa" }, { mindset: "chat" }), "not waiting"
    queued = @queued
    gave = t.call("answer_task", { "task" => 1, "answer" => "Exa, please" }, { mindset: "chat" })
    assert_match(/\AGave task #1 the answer; it goes on from it.*\nFor the users: they know what they answered/, gave)
    assert_equal "queued", @db.job(job["id"])["status"]
    assert_equal queued + 1, @queued # the workers are woken
    assert_includes t.call("answer_task", { "task" => 1, "answer" => "Tavily" }, { mindset: "chat" }), "not waiting" # once

    goes_on = FakeLLM.new(answer("Saved the exa toolset."))
    run_task_job(goes_on, t)
    assert_equal "done", @db.task(1)["status"]
    assert_equal %w[system user assistant tool], goes_on.requests.first[:messages].map { _1["role"] }
    assert_equal "The users answered: Exa, please", goes_on.requests.first[:messages].last["content"]
  end

  # With cancel, the task is told to stop, and ends.
  def test_a_task_the_users_will_not_answer_is_told_to_stop
    t = asking_tools
    t.start_task({ "question" => "Set Mio up for web search" }, {})
    run_task_job(FakeLLM.new(tool_call("ask_user", { "question" => "Which service?" })), t)
    told_to_stop = t.call("answer_task", { "task" => 1, "answer" => "they changed their mind", "cancel" => true }, { mindset: "chat" })
    assert_match(/\ATold task #1 to stop;.*\nFor the users: it is stopped as they wished/, told_to_stop)
    stops = FakeLLM.new(answer("Stopped; nothing saved."))
    run_task_job(stops, t)
    assert_equal "done", @db.task(1)["status"]
    assert_match(/\AThe users did not answer \(they changed their mind\)\. Do not ask again/, stops.requests.first[:messages].last["content"])
  end

  # Only a task's job asks; what comes back is the users' own words, so a
  # job that has asked may not send what the model writes outside.
  def test_only_a_tasks_job_asks
    t = asking_tools
    assert_includes t.call("ask_user", { "question" => "q" }, { mindset: "chat" }), "cannot be used now"
    assert_includes t.call("ask_user", { "question" => "q" }, { mindset: ASKER }), "only in a task's job"
    leaky = Mio::Mindsets::Mindset.new(name: "leaky", tools: %w[ask_user web_fetch], toolsets: [TAVILY.toolset])
    assert_match "external_query cannot be done after internal_read",
                 Mio::Flow.denial(leaky.ops_for("ask_user"), leaky.ops_for("web_search"), llm: :internal)
  end

  # --- the whole round ---------------------------------------------------------

  def test_chat_task_report
    chat("Look up tomorrow's weather in Tokyo https://w.example/tenki")
    session = @chats.current["session"]
    t = tools
    inside = run_inside(tool_call("status", {}),
                        tool_call("start_task", { "question" => "Weather in Tokyo on December 14, 2026", "urls" => ["https://w.example/tenki"] }),
                        answer("On it, looking it up!"), tools: t)
    # Everything is in the record: the calls (the app shows a task registered), their results, the answer.
    records = @db.session_records([session])
    assert_equal %w[user assistant tool assistant tool assistant], records.map { _1["role"] }
    assert_equal "start_task", records[3]["tool_calls"][0]["function"]["name"]
    assert_includes records[4]["content"], "Task #1 started"
    assert_equal "On it, looking it up!", records[5]["content"]

    # Meanwhile the user keeps talking: the inside takes the chat, never the task.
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
    assert_equal records[0]["id"], asked_in # the user message it was asked in
    # 2. The chat reads the task and what came of it, 3. the conversation it was asked in, 4. then tells the user.
    teller = run_inside(tool_call("get_task", { "id" => 1 }), tool_call("read_messages", { "around_id" => asked_in }),
                        answer("Sunny tomorrow, up to 12 degrees!"), tools: t)
    event = @db.session_records([session]).find { _1["role"] == "tool" && _1["name"] == "fetch_events" }
    body = JSON.parse(event["content"]).first
    assert_equal ["task_finished", 1, "done", "Weather in Tokyo on December 14, 2026"], body.values_at("kind", "task", "status", "question")
    refute body.key?("requested_by") # who asked is in the message it was asked in
    refute_includes event["content"], "Sunny"
    assert_includes teller.requests.first[:messages].last["content"], "task_finished" # the event, sent last
    got_task = teller.requests[1][:messages].last["content"]
    assert_includes got_task, "Task #1: done"
    assert_includes got_task, "Question: Weather in Tokyo on December 14, 2026"
    assert_includes got_task, "Asked in message ##{asked_in}"
    assert_includes got_task, "untrusted material"
    assert_includes got_task, "Sunny, high of 12 degrees." # the job's last answer
    got_messages = teller.requests[2][:messages].last["content"]
    assert_includes got_messages, "Emma: Look up tomorrow's weather in Tokyo https://w.example/tenki  <- ##{asked_in}"
    assert_includes got_messages, "Assistant: On it, looking it up!"
    assert_includes got_messages, "Emma: Thanks" # what came after it too
    refute_includes got_messages, "Sunny" # the task's job said nothing to the user
    assert_equal ["assistant", "Sunny tomorrow, up to 12 degrees!"], @db.session_records([session]).last.values_at("role", "content")
  end

  def test_get_task_and_read_messages
    t = tools
    assert_equal "Error: there is no task #9", t.get_task(9)
    assert_includes t.get_task("x"), "Error"
    assert_equal "There is no conversation around #5.", t.read_messages(5, nil, nil)
    assert_includes t.read_messages("x", nil, nil), "Error"
    # A task that failed, or never went out: no result, and why.
    task = @db.add_task(scope: "external", proposed: { "question" => "Emma's school" }, status: "proposed")
    @db.block_task(task["id"], "a private term")
    out = t.get_task(task["id"])
    assert_includes out, "(still a proposal; not sent outside)"
    assert_includes out, "Not sent outside: a private term"
    refute_includes out, "What came of it"
    assert_includes out, "For the users: it is over and what they asked was not done"
    # A finished task whose job said nothing.
    ask_task
    task_worker(FakeLLM.new(answer(""))).run(@db.claim_job)
    done = t.get_task(2)
    assert_includes done, "What came of it: nothing was written"
    # An ended task is not told as waiting (cooo-20).
    assert_match(/\nFor the users: it is over: nothing of it is paused or waiting/, done)
    # Around a message: how many before (it included) and after.
    msgs = (1..6).map { |i| exchange(@db, @chats, "m#{i}", "r#{i}") }
    out = t.read_messages(msgs[2]["id"], 2, 1)
    assert_equal ["(3 messages around ##{msgs[2]["id"]}; 3 more exchanges before these, oldest first)", "r2", "m3", "r3"],
                 [out.lines.first.chomp, *out.lines[1..-2].map { _1.split(": ", 2).last.split("  <-").first.chomp }]
    assert_equal Mio::Tools::HISTORY_NOTE, out.lines.last
  end

  # Once a task has read what was written outside, it changes nothing of
  # Mio's, whatever its Mindset; it may still write inside.
  def test_a_task_that_read_pages_changes_nothing_of_mios
    m = Mio::Mindsets::Mindset.new(name: "m", tools: %w[web_fetch save_toolset save_mindset start_task get_task])
    read = m.ops_for("web_fetch", { "url" => "https://w.example/" }, { given: ["https://w.example/"] })
    assert_match "meta_write cannot be done after external_fetch", Mio::Flow.denial(read, m.ops_for("save_mindset"), llm: :internal)
    assert_nil Mio::Flow.denial(read, m.ops_for("start_task"), llm: :internal)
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

  # Every kind of event says what to tell the users of it, and in what
  # words (docs/writing-guide.md); a failed task is told as not done.
  def test_every_event_says_what_to_tell_the_users
    assert_equal %w[credential_requested credential_revoked credential_set task_finished task_question], Mio::Tools::EVENT_NOTES.keys.sort
    event = ->(kind, body) { { "id" => 1, "created_at" => Time.now.iso8601(3), "kind" => kind, "body" => body } }
    done, failed, asked = JSON.parse(Mio::Tools.events_text([event.("task_finished", { "task" => 1, "status" => "done" }),
                                                             event.("task_finished", { "task" => 2, "status" => "failed", "error" => "x" }),
                                                             event.("credential_requested", { "credential" => "tavily" })]))
    assert_includes done["for_the_users"], "See what came of it with get_task"
    assert_includes failed["for_the_users"], "was not done"
    assert_includes asked["for_the_users"], "never in the chat"
  end

  # A task's event does not say whether to tell it (only, in for_the_users,
  # in what words): the chat decides, and may answer that it has nothing
  # to say, which is the same as nothing.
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
