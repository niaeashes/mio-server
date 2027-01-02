require_relative "test_helper"

class AgentTest < Minitest::Test
  include TestHelpers

  def setup
    @db = Mio::DB.new(":memory:")
    @sessions = Mio::Sessions.new(db: @db)
    @chats = chats_for(@db, sessions: @sessions)
    @tools = Mio::Tools.new(db: @db, sessions: @sessions)
    @statuses = []
    @published = []
  end

  def agent(llm, config: default_config, tools: @tools)
    Mio::Agent.new(db: @db, llm: llm, tools: tools, persona: persona, config: config, sessions: @sessions,
                   on_status: ->(s) { @statuses << s }, on_record: ->(r) { @published << r })
  end

  # The chat's job, claimed as the worker does.
  def claim = @db.jobs.claim(priorities: %w[high])

  def session = @chats.current

  # The chat's job is done with its run, as the worker decides it
  # (Worker#rest): "queued" / "waiting".
  def rest
    s = session
    @db.jobs.rest(s) do
      records = @db.session_records([s])
      Mio::Records.input_left?(records) || (Mio::Records.open_calls(records).empty? && @db.pending_events?)
    end
  end

  # Stands in for the model, calling `hook` before answering request n (0-based).
  class HookedLLM < TestHelpers::FakeLLM
    def initialize(*responses, hooks: {})
      super(*responses)
      @hooks = hooks
    end

    def chat(**kw)
      @hooks[requests.size]&.call
      super
    end
  end

  # Arguments that are no JSON object are recorded as the model sent them,
  # and the call is not run with arguments it never gave: it is told so.
  def test_arguments_that_are_no_json_object_are_kept_and_not_run
    say(@chats, "Find the dog")
    broken = { "message" => { "content" => "", "tool_calls" => [{ "function" => { "name" => "search_history", "arguments" => "{\"query\": dog" } }] } }
    llm = FakeLLM.new(broken, answer("Sorry."))
    agent(llm).run(claim)
    call, result = @db.session_records([session])[1, 2]
    assert_equal({ "name" => "search_history", "arguments" => {}, "raw_arguments" => "{\"query\": dog" }, call["tool_calls"][0]["function"])
    assert_match(/\AError: the arguments were not a JSON object, so search_history was not called/, result["content"])
  end

  # Tools until the model answers; everything goes into the record.
  def test_tools_then_the_answer_all_recorded
    say(@chats, "What was the dog's name we talked about?")
    llm = FakeLLM.new(
      tool_call("search_history", { "query" => "dog" }),
      tool_call("read_messages", {}),
      answer("Pochi it is, indeed."),
    )
    job = claim
    assert_equal "chat", job["mindset"]
    assert_equal "Pochi it is, indeed.", agent(llm).run(job)

    assert_equal %w[user assistant tool assistant tool assistant], @db.session_records([session]).map { _1["role"] }
    records = @db.session_records([session])
    assert_equal "search_history", records[1]["tool_calls"][0]["function"]["name"]
    assert_equal records[1]["tool_calls"][0]["id"], records[2]["tool_call_id"]
    assert_match(/\A\h{8}-\h{4}-7\h{3}-\h{4}-\h{12}\z/, records[2]["tool_call_id"]) # its own id (UUIDv7)
    assert_equal "search_history", records[2]["name"]
    assert_equal [true, false, false, false, false, true], records.map { Mio::Records.said_in_chat?(_1) }
    # Each was published as it was added (the user's message by Chats).
    assert_equal records.drop(1).map { _1["id"] }, @published.map { _1["id"] }

    assert_equal [true, true, true], llm.requests.map { _1[:think] }
    # Same system prompt and tools in every request.
    assert_equal 1, llm.requests.map { _1[:messages].first }.uniq.size
    assert llm.requests.all? { _1[:tools] == Mio::Mindsets::CHAT.definitions }
    assert_equal %w[reply ask_choice fetch_events join_previous_session start_task get_task answer_task status read_mindsets search_history read_messages load_skill],
                 Mio::Mindsets::CHAT.tool_names
    system = llm.requests.first[:messages].first["content"]
    assert_includes system, "Reply in your own voice, as yourself. About 80 characters; at most 160."
    assert_includes system, Mio::Mindsets::CHAT.prompt
    assert_includes system, "#{Mio::Agent::CHARACTER}You are Testy."
    assert_includes @statuses, "Searching earlier conversation"
    # The time goes on the user message, not in the system prompt.
    assert_match(/\A\[\d{4}-\d\d-\d\d\(\w{3}\) \d\d:\d\d\]\nWhat was the dog/, llm.requests.first[:messages].last["content"])
    # The second request is the first plus what came of it: the same bytes up front.
    first, second = llm.requests[0][:messages], llm.requests[1][:messages]
    assert_equal JSON.generate(first), JSON.generate(second[0, first.size])
  end

  # reply says something in the middle of the turn, and the turn goes on:
  # its text is the content of the call's record, so it is shown and read
  # back as anything said; the answer at the end is said too.
  def test_reply_is_said_and_the_turn_goes_on
    say(@chats, "Is it in the records?")
    llm = FakeLLM.new(tool_call("reply", { "text" => "Checking the records now." }), tool_call("status", {}), answer("Nothing there."))
    assert_equal "Nothing there.", agent(llm).run(claim)
    records = @db.session_records([session])
    assert_equal %w[user assistant tool assistant tool assistant], records.map { _1["role"] }
    assert_equal "Checking the records now.", records[1]["content"]
    assert_equal "reply", records[1]["tool_calls"][0]["function"]["name"]
    assert_includes records[2]["content"], "Your turn goes on"
    # What it sent is before the users now: the result says not to say it again (cooo-17).
    assert_includes records[2]["content"], "For the users: they already have this message; do not say it again"
    assert_equal [true, true, false, false, false, true], records.map { Mio::Records.said_in_chat?(_1) }
    # Only the chat replies; nothing empty is sent.
    assert_includes @tools.call("reply", { "text" => " " }, { mindset: "chat" }), "Error"
    other = Mio::Mindsets::Mindset.new(name: "other", tools: %w[reply ask_choice])
    assert_includes @tools.call("reply", { "text" => "hi" }, { mindset: other }), "only in the chat"
  end

  # After a reply, a user message has been answered: ending with nothing
  # more to say is not a failure (without one it is:
  # test_an_empty_answer_to_the_user_fails).
  def test_nothing_more_after_a_reply
    say(@chats, "Hi")
    llm = FakeLLM.new(tool_call("reply", { "text" => "Hello!" }), answer(Mio::Prompts::NOTHING_TO_SAY))
    assert_equal "", agent(llm).run(claim)
    assert_equal ["Hi", "Hello!"], @db.session_records([session]).select { Mio::Records.said_in_chat?(_1) }.map { _1["content"] }
  end

  def test_inside_has_no_web_tools
    names = ->(defs) { defs.map { _1.dig(:function, :name) } }
    refute_includes names.(@tools.definitions("chat")), "web_search"
    refute_includes names.(@tools.definitions("chat")), "web_fetch"
    assert_includes names.(@tools.definitions("chat")), "start_task"
    assert_includes @tools.call("web_search", { "query" => "x" }), "unknown tool"
    refute_match(/web_search|web_fetch/, Mio::Agent::RULES)
  end

  # The ids a model gives may repeat: each call gets one of its own.
  def test_each_call_gets_an_id_of_its_own
    say(@chats, "Look back")
    again = { "message" => { "content" => "", "tool_calls" => [{ "id" => "call_0", "function" => { "name" => "read_messages", "arguments" => {} } }] } }
    agent(FakeLLM.new(again, again, answer("Done."))).run(claim)
    ids = @db.session_records([session]).filter_map { _1["tool_call_id"] }
    assert_equal 2, ids.uniq.size
    refute_includes ids, "call_0"
  end

  # No checkpoint: the record is where the job stands.
  def test_a_crashed_job_resumes_from_the_record
    say(@chats, "Look it up")
    job = claim
    crashing = FakeLLM.new(tool_call("read_messages", {})) # dies on the 2nd call
    assert_raises(RuntimeError) { agent(crashing).run(job) }

    @db.jobs.requeue(session) # a crash: the job is made again from the records
    job = claim
    resumed = FakeLLM.new(answer("Final"))
    assert_equal "Final", agent(resumed).run(job)
    assert_equal %w[user assistant tool], resumed.requests.first[:messages].drop(1).map { _1["role"] }
  end

  # A call whose result was never recorded may have changed something: it
  # is not run again, it is told so.
  def test_a_call_cut_off_is_not_run_again
    rec = say(@chats, "Look up the weather")
    @db.add_record(session_id: rec["session_id"], role: "assistant", content: "",
                   tool_calls: [{ "id" => "c1", "function" => { "name" => "start_task", "arguments" => { "question" => "q" } } }])
    llm = FakeLLM.new(answer("Not sure it went through; shall I try again?"))
    agent(llm).run(claim)
    cut = @db.session_records([session])[2]
    assert_equal ["tool", "c1", "start_task", Mio::Agent::CUT_CALL], cut.values_at("role", "tool_call_id", "name", "content")
    assert_empty @db.tasks # not run
    assert_equal Mio::Agent::CUT_CALL, llm.requests.first[:messages].last["content"]
  end

  # A call is recorded as its tool prepared it, and run as recorded
  # (cooo-25): start_task's question is put on one line before it is saved.
  def test_a_call_is_recorded_as_prepared
    say(@chats, "Look it up")
    tools = Mio::Tools.new(db: @db, sessions: @sessions, task_desk: Mio::TaskDesk.new(db: @db))
    llm = FakeLLM.new(tool_call("start_task", { "question" => "  Weather in\n Tokyo  ", "urls" => " " }), answer("On it."))
    agent(llm, tools: tools).run(claim)
    call = @db.session_records([session])[1]["tool_calls"][0]
    assert_equal({ "question" => "Weather in Tokyo", "urls" => [] }, call.dig("function", "arguments"))
    assert_equal "Weather in Tokyo", Mio::Tasks.content(@db.tasks.first)["question"]
    # The model is sent the call as recorded.
    assert_equal call, llm.requests[1][:messages][-2]["tool_calls"][0]
  end

  # What prepare refuses is not run: its error is the call's result.
  def test_a_call_prepare_refuses_is_not_run
    say(@chats, "Look it up")
    tools = Mio::Tools.new(db: @db, sessions: @sessions, task_desk: Mio::TaskDesk.new(db: @db))
    llm = FakeLLM.new(tool_call("start_task", { "question" => " \n" }), tool_call("start_task", { "question" => "x" * 201 }),
                      answer("Could not."))
    agent(llm, tools: tools).run(claim)
    results = @db.session_records([session]).select { _1["role"] == "tool" }
    assert_equal ["Error: question is empty", "Error: question can be at most 200 characters"], results.map { _1["content"] }
    assert_equal %w[start_task start_task], results.map { _1["name"] }
    assert_empty @db.tasks
  end

  # A field a tool writes into its call is the tool's: what the model put
  # there (seeing it in the history) is overwritten before it is recorded,
  # and the tool runs with the tool's.
  def test_a_field_prepare_writes_overwrites_the_models
    say(@chats, "How do things stand?")
    seen = []
    prepare = ->(args, context) { args.merge("stamp" => "given-#{context[:session]}") }
    with_tool("status", prepare: prepare) do |orig|
      handler = proc { |args, context| seen << args; instance_exec(args, context, &orig.handler) }
      with_tool("status", handler: handler) do
        llm = FakeLLM.new(tool_call("status", { "stamp" => "forged" }), answer("All fine."))
        job = claim
        agent(llm).run(job)
        call = @db.session_records([session])[1]["tool_calls"][0]
        assert_equal({ "stamp" => "given-#{job["session"]}" }, call.dig("function", "arguments"))
        assert_equal [{ "stamp" => "given-#{job["session"]}" }], seen
      end
    end
    # A tool without prepare passes its arguments as they are.
    assert_equal({ "a" => 1 }, Mio::Tool.find("get_task").prepare_call({ "a" => 1 }))
  end

  # A prepare that fails is that call's error; the other calls of the same
  # answer are still recorded and run.
  def test_a_prepare_that_fails_costs_only_its_call
    calls = { "message" => { "content" => "", "tool_calls" => [
      { "function" => { "name" => "status", "arguments" => {} } },
      { "function" => { "name" => "read_messages", "arguments" => {} } },
    ] } }
    say(@chats, "How do things stand?")
    with_tool("status", prepare: ->(_args, _context) { raise "broken" }) do
      agent(FakeLLM.new(calls, answer("All fine."))).run(claim)
    end
    results = @db.session_records([session]).select { _1["role"] == "tool" }
    assert_equal %w[status read_messages], results.map { _1["name"] }
    assert_equal "Error: status could not take this call (RuntimeError: broken)", results[0]["content"]
    refute results[1]["content"].start_with?("Error"), results[1]["content"]
    # Giving neither the arguments nor an error is an error too.
    nothing = Mio::Tool.find("status").with(prepare: ->(_args, _context) { nil })
    assert_equal "Error: status could not take this call (TypeError: prepare gave NilClass, not the arguments or an error)",
                 nothing.prepare_call({})
  end

  # The router's calls go through prepare as the Agent's do: sent back as
  # prepared, and not run when refused.
  def test_the_router_prepares_its_calls
    ran = []
    with_tool("read_recipe", prepare: ->(args, _context) { args["name"] == "bad" ? "Error: no such recipe" : args.merge("stamp" => "given") }) do |orig|
      handler = proc { |args, context| ran << args; instance_exec(args, context, &orig.handler) }
      with_tool("read_recipe", handler: handler) do
        llm = FakeLLM.new(tool_call("read_recipe", { "name" => "bad" }), tool_call("read_recipe", { "stamp" => "forged" }), answer("none"))
        Mio::Router.new(llm: llm, tools: Mio::Tools.new(db: @db)).choose({ "question" => "q" }, [])
        sent = llm.requests.last[:messages]
        assert_equal "Error: no such recipe", sent[-3]["content"]
        assert_equal({ "stamp" => "given" }, sent[-2]["tool_calls"][0].dig("function", "arguments"))
        assert_equal [{ "stamp" => "given" }], ran
      end
    end
  end

  # Every call and result stays in the record, and the model sees them
  # again later: not only what it said.
  def test_what_was_done_is_seen_again
    say(@chats, "Will it rain tomorrow?")
    llm = FakeLLM.new(tool_call("status", {}), answer("Let me check."))
    job = claim
    agent(llm).run(job)
    assert_equal "waiting", rest # as the worker does
    say(@chats, "Thanks")
    llm = FakeLLM.new(answer("You're welcome!"))
    agent(llm).run(claim)
    sent = llm.requests.first[:messages].drop(1)
    assert_equal %w[user assistant tool assistant user], sent.map { _1["role"] }
    assert_equal "status", sent[1]["tool_calls"][0]["function"]["name"]
    assert_equal sent[1]["tool_calls"][0]["id"], sent[2]["tool_call_id"]
    assert_equal "Let me check.", sent[3]["content"]
  end

  def test_window_jumps_and_notes_older_turns
    unit = Mio::Agent.estimate_tokens("[2026-12-12(Sat) 14:03]\n#{"a" * 80}") + Mio::Agent.estimate_tokens("b" * 80)
    # budget = 1.5 units, so the window holds up to 3 and is cut back to 1.
    cfg = Mio::Config.new(config_values(agent: { history_tokens: (unit * 3 + 1) / 2 }))
    a = agent(FakeLLM.new, config: cfg)
    3.times { exchange(@db, @chats, "a" * 80, "b" * 80) }
    window = -> { a.window(session, @db.session_records([session])) }

    assert_equal 6, window.call.size # 3 units fit in 2x

    t4 = exchange(@db, @chats, "a" * 80, "b" * 80) # 4 units > 2x -> cut back to the budget (1 unit)
    assert_equal [t4["id"]], window.call.map { _1["id"] }.first(1)
    assert_equal 2, window.call.size

    exchange(@db, @chats, "a" * 80, "b" * 80) # the window grows again from t4 instead of sliding
    assert_equal 4, window.call.size
    assert_equal t4["id"], window.call.first["id"]

    say(@chats, "That thing earlier")
    llm = FakeLLM.new(answer("Final"))
    agent(llm, config: cfg).run(claim)
    sent = llm.requests.first[:messages]
    assert_equal 1 + 4 + 1, sent.size # system, t4 and t5 (2 records each), latest
    # The note goes on the first message sent, so it stays the same until the window jumps.
    assert_match(/\A\(There are 3 exchanges before this conversation\. The oldest is from \d{4}-\d\d-\d\d\..*\)\n\[.*\]\na+\z/, sent[1]["content"])
    assert_match(/\A\[.*\]\nThat thing earlier\z/, sent.last["content"])
  end

  def test_no_note_without_older_turns
    exchange(@db, @chats, "Hello", "Hello!")
    say(@chats, "How are you?")
    llm = FakeLLM.new(answer("Fine"))
    agent(llm).run(claim)
    assert_match(/\A\[\d{4}-\d\d-\d\d\(\w{3}\) \d\d:\d\d\]\nHello\z/, llm.requests.first[:messages][1]["content"])
  end

  def test_rules_ask_for_facts
    assert Mio::Agent::RULES.start_with?("# On facts\n")
    assert_includes Mio::Agent::RULES, "Apart from the tools, nothing else is working for you"
    say(@chats, "Hi")
    llm = FakeLLM.new(answer("Hello"))
    agent(llm).run(claim)
    # How it works comes first, before the persona.
    assert llm.requests.first[:messages].first["content"].start_with?("# How you work\n")
    assert_includes Mio::Agent::SELF, '"looking it up" or "taking care of it" means starting a task'
  end

  def test_how_things_stand_is_asked_with_status_not_told_in_the_message
    @db.add_task(content: { "question" => "Tomorrow's weather in Tokyo" })
    assert_includes Mio::Agent::RULES, "check with status before saying"
    say(@chats, "Is any task under way?")
    llm = FakeLLM.new(tool_call("status", {}), answer("There's 1!"))
    agent(llm).run(claim)
    refute_includes llm.requests.first[:messages].last["content"], "Tomorrow's weather in Tokyo"
    # Asked, it is told.
    assert_includes llm.requests[1][:messages].last["content"], "queued \"Tomorrow's weather in Tokyo\""
    assert_includes @statuses, "Checking the records"
  end

  def test_history_tools_only_see_before_the_window
    t1 = exchange(@db, @chats, "Let's take next week's trip to LA", "LA, nice")
    t2 = exchange(@db, @chats, "Curry rice tonight", "Sounds good")
    # Said: what Mio wrote alongside a tool call. Not said: a tool call with
    # nothing written, its result, an answer that said nothing.
    @db.add_record(session_id: session, role: "assistant", content: "LA, got it",
                   tool_calls: [{ "id" => "x", "function" => { "name" => "status", "arguments" => {} } }])
    @db.add_record(session_id: session, role: "tool", content: "LA tool result", tool_call_id: "x", name: "status")
    @db.add_record(session_id: session, role: "assistant", content: "",
                   tool_calls: [{ "id" => "y", "function" => { "name" => "status", "arguments" => {} } }])
    mio_said(@db, t2, "")
    t3 = exchange(@db, @chats, "Find a hotel in LA", "Will do") # inside the visible window
    ctx = { before: t3["id"] }

    out = @tools.call("read_messages", {}, ctx) # just before the window, oldest first
    assert_match(/\A\(5 messages just before the visible conversation; nothing before these, oldest first\)\n#{ref(t1["id"])} /, out)
    assert_match(/#{ref(t1["id"])} \d{4}-\d\d-\d\d\(\w{3}\) \d\d:\d\d Emma: Let's take next week's trip/, out)
    assert_includes out, "Assistant: LA, nice" # no assistant name given to Tools
    assert_includes out, "Assistant: LA, got it"
    refute_includes out, "hotel"
    refute_includes out, "tool result"
    refute_match(/Assistant: $/, out)

    out = @tools.call("read_messages", JSON.generate("before" => 3), ctx)
    assert_includes out, "Curry rice"
    refute_includes out, "trip"
    assert_includes out, "1 more exchanges before these"
    out = @tools.call("read_messages", { "around_id" => ref(t2["id"]), "after" => 0 }, ctx) # further back
    assert_includes out, "trip"
    assert_includes out, "Curry rice tonight  <- #{ref(t2["id"])}"
    assert_includes out, "nothing before these"
    assert_includes @tools.call("read_messages", { "around_id" => ref(t3["id"]) }, ctx), "hotel" # by its ID, wherever it is
    assert_equal "There is no conversation before this.", @tools.call("read_messages", {}, { before: t1["id"] })

    out = @tools.call("search_history", { "query" => "LA" }, ctx) # 2 chars: LIKE
    assert_includes out, "Found 3"
    assert_includes out, "LA, nice"
    assert_includes out, "LA, got it"
    refute_includes out, "hotel"
    refute_includes out, "tool result"
    out = @tools.call("search_history", { "query" => "curry" }, ctx) # 3+ chars: FTS5 trigram
    assert_includes out, "#{ref(t2["id"])} "
    out = @tools.call("search_history", { "query" => "curry　trip" }, ctx) # a full-width space separates terms too
    assert_includes out, "Curry rice"
    assert_includes out, "trip"
    assert_includes @tools.call("search_history", { "query" => "result" }, ctx), "was found" # tool results are not searched
    assert_includes @tools.call("search_history", { "query" => "sushi" }, ctx), "was found"
    assert_includes @tools.call("search_history", { "query" => %("100%_ OR) }, ctx), "was found"
  end

  # What a record holds hidden from models (Records): the model is not
  # sent it, nor do the history tools find or show it; a tool's resume
  # reads it in the session's records.
  def test_what_a_record_hides_from_models_is_never_given_to_one
    secret = "the users' own words, kept from the model"
    old = say(@chats, "Rewrite it")
    @db.add_record(session_id: session, role: "assistant", content: "",
                   tool_calls: [{ "id" => "w", "function" => { "name" => "rewrite", "arguments" => {} } }])
    @db.add_record(session_id: session, role: "tool", tool_call_id: "w", name: "rewrite", content: "The users rewrote it.",
                   hidden_from_models: { "text" => secret })
    mio_said(@db, old, "Thanks")
    said = @db.add_record(session_id: session, role: "user", content: "Here it is", speaker_name: "Emma",
                          hidden_from_models: { "text" => secret })
    assert_equal({ "text" => secret }, @db.record(said["id"])["hidden_from_models"])
    assert_nil @db.record(old["id"])["hidden_from_models"]
    assert_raises(ArgumentError) { @db.add_record(session_id: session, role: "user", content: "x", hidden_from_models: secret) }

    llm = FakeLLM.new(tool_call("search_history", { "query" => "kept" }), tool_call("read_messages", { "around_id" => ref(said["id"]) }),
                      answer("Got it."))
    agent(llm).run(claim)
    rest
    sent = JSON.generate(llm.requests.map { _1[:messages] })
    assert_includes sent, "The users rewrote it."
    assert_includes sent, "Here it is"
    refute_includes sent, "kept from the model"
    ctx = { before: nil }
    assert_includes @tools.call("search_history", { "query" => "kept from" }, ctx), "was found"
    assert_includes @tools.call("search_history", { "query" => "own" }, ctx), "was found" # LIKE too
    out = @tools.call("read_messages", {}, ctx)
    assert_includes out, "Here it is"
    refute_includes out, "kept from the model"

    # A call that waits: its tool's resume is given the records, what they hide from models and all.
    say(@chats, "Again")
    @db.add_record(session_id: session, role: "assistant", content: "",
                   tool_calls: [{ "id" => "v", "function" => { "name" => "rewrite", "arguments" => {} } }])
    seen = nil
    tools = Object.new
    tools.define_singleton_method(:resume) do |_name, _args, context|
      seen = context[:records].filter_map { _1["hidden_from_models"] }
      Mio::Tools::AWAIT
    end
    assert_nil agent(FakeLLM.new, tools: tools).run(claim)
    assert_equal [{ "text" => secret }] * 2, seen
  end

  def test_model_reads_history_before_the_window
    exchange(@db, @chats, "The dog's name is Pochi", "Cute name")
    say(@chats, "What was the dog's name we talked about?")
    # A budget so small that everything before the message is outside the window.
    cfg = Mio::Config.new(config_values(agent: { history_tokens: 1 }))
    llm = FakeLLM.new(tool_call("search_history", { "query" => "dog" }), answer("Pochi!"))
    assert_equal "Pochi!", agent(llm, config: cfg).run(claim)
    assert_equal 2, llm.requests.first[:messages].size # system, the message
    assert_includes llm.requests[1][:messages].last["content"], "The dog's name is Pochi"
  end

  # Nothing to show for a user message: the job fails (the user sees it
  # in the status), and nothing is recorded.
  def test_an_empty_answer_to_the_user_fails
    say(@chats, "Hi")
    assert_raises(RuntimeError) { agent(FakeLLM.new(answer(""))).run(claim) }
    assert_equal %w[user], @db.session_records([session]).map { _1["role"] }
  end

  # A user message that comes while the model is inferring stops it: that
  # answer is not recorded, and the model is asked again with the message.
  def test_a_user_message_stops_the_inference
    say(@chats, "Plan dinner")
    llm = HookedLLM.new(answer("How about curry?"), answer("Sushi, then!"), hooks: { 0 => -> { say(@chats, "Not curry, please") } })
    assert_equal "Sushi, then!", agent(llm).run(claim)
    assert_equal [%w[user Plan\ dinner], ["user", "Not curry, please"], ["assistant", "Sushi, then!"]], transcript(@db, session)
    assert_match(/Not curry, please\z/, llm.requests[1][:messages].last["content"])
  end

  # One that comes while tools run is recorded between the call and its
  # result, and sent after the result.
  def test_a_user_message_during_tools_is_sent_after_their_results
    say(@chats, "What's up?")
    tools = Object.new
    tools.define_singleton_method(:definitions) { |*_a, **_k| [] }
    chats, db = @chats, @db
    tools.define_singleton_method(:call) do |*_a|
      chats.post_message("Also, the weather?", speaker_name: "Emma")
      "nothing"
    end
    llm = FakeLLM.new(tool_call("status", {}), answer("Nothing, and sunny."))
    agent(llm, tools: tools).run(claim)
    assert_equal %w[user assistant user tool assistant], db.session_records([session]).map { _1["role"] }
    assert_equal %w[system user assistant tool user], llm.requests[1][:messages].map { _1["role"] }
  end

  # Events wait for the next break, then come as a call of fetch_events and
  # its result; the chat may say nothing of them.
  def test_events_come_as_fetch_events_at_the_next_break
    say(@chats, "Hi")
    task = Mio::ID.new
    llm = HookedLLM.new(answer("Hello!"), answer(Mio::Prompts::NOTHING_TO_SAY),
                        hooks: { 0 => -> { @chats.post_event("task_finished", { "task" => task, "status" => "done" }) } })
    agent(llm).run(claim)
    records = @db.session_records([session])
    # The event did not stop the answer it came during.
    assert_equal [%w[user Hi], %w[assistant Hello!], ["assistant", ""], %w[tool], ["assistant", ""]], # saying nothing is nothing
                 records.map { [_1["role"], _1["content"]] }.each_with_index.map { |(r, c), i| i == 3 ? [r] : [r, c] }
    call, result = records[2], records[3]
    assert_equal "fetch_events", call["tool_calls"][0]["function"]["name"]
    assert_equal [call["tool_calls"][0]["id"], "fetch_events"], result.values_at("tool_call_id", "name")
    assert_match Mio::ID::FULL, result["tool_call_id"] # one of Mio's ids, as every call's
    # The task as the model is shown it; the event's own id, which it has no use for, not at all.
    assert_equal [{ "kind" => "task_finished", "task" => ref(task), "status" => "done" }],
                 JSON.parse(result["content"]).map { _1.except("at", "for_the_users") }
    assert_match(/get_task.*Do not speak of tasks or events/, JSON.parse(result["content"]).first["for_the_users"])
    assert_equal %w[system user assistant assistant tool], llm.requests[1][:messages].map { _1["role"] }
    refute Mio::Records.said_in_chat?(records[2]) # the call that brought the events
    refute Mio::Records.said_in_chat?(records[4])
    assert Mio::Records.said_in_chat?(records[1])
    assert_equal [], JSON.parse(@tools.call("fetch_events", {}, { mindset: "chat", session: session })) # delivered once
  end

  # Events are marked delivered only with the records that tell them: a
  # write that fails between leaves them to be delivered again.
  def test_events_are_not_taken_without_the_records_that_tell_them
    say(@chats, "Hi")
    @chats.post_event("task_finished", { "task" => Mio::ID.new, "status" => "done" })
    failing = @db.method(:add_record)
    @db.define_singleton_method(:add_record) do |**kw|
      raise "the disk is gone" if kw[:name] == "fetch_events"
      failing.call(**kw)
    end
    assert_raises(RuntimeError) { agent(FakeLLM.new(answer("Hello!"))).send(:deliver_events, { "session" => session }, session) }
    assert @db.pending_events?
    assert_empty @db.session_records([session]).select { _1["role"] == "assistant" }
  end

  # fetch_events keeps what it took until its result is recorded: a call cut
  # off before that gives the same events when it resumes.
  def test_a_fetch_events_cut_off_gives_its_events_again
    say(@chats, "Hi")
    @chats.post_event("task_finished", { "task" => Mio::ID.new, "status" => "done" })
    context = { mindset: "chat", session: session, call_id: Mio::Tool.call_id }
    taken = JSON.parse(@tools.call("fetch_events", {}, context))
    assert_equal ["task_finished"], taken.map { _1["kind"] }
    refute @db.pending_events?
    assert_equal taken, JSON.parse(@tools.resume("fetch_events", {}, context))
  end

  # --- ask_choice ---

  CHOICE = { "question" => "Which web search service?", "recommended" => "tavily", "why" => "free without a card",
             "options" => [{ "name" => "tavily", "label" => "Tavily", "about" => "1,000 free searches a month" },
                           { "name" => "exa", "label" => "Exa", "about" => "$10 free a month" },
                           { "name" => "none", "label" => "Not now" }] }.freeze

  def call_of(rec) = rec["tool_calls"].find { _1.dig("function", "name") == "ask_choice" }

  # The call has no result until the users choose: nothing goes on, the
  # chat waits. Their choice is kept in the chat and wakes it; the tool
  # gives it as the call's result, and the chat goes on from it. The choice
  # itself is not sent.
  def test_ask_choice_waits_for_the_users_and_their_choice_is_its_result
    say(@chats, "Set it up?")
    llm = FakeLLM.new(tool_call("ask_choice", CHOICE))
    assert_nil agent(llm).run(claim)
    records = @db.session_records([session])
    assert_equal %w[user assistant], records.map { _1["role"] } # no result: no step after it
    call = call_of(records[1])
    assert_equal CHOICE, call.dig("function", "arguments") # as the model gave it: the app draws it
    assert_equal [call["id"]], Mio::Records.open_calls(records).map { _1["id"] }
    assert_equal "waiting", rest
    refute @chats.pending?(session)
    assert_nil @db.jobs.get(session) # a waiting chat has no job

    # Not an option, or not the call it waits for: refused, nothing recorded.
    assert_raises(Mio::Chats::NoOption) { @chats.choose(call["id"], "brave", speaker_name: "Emma") }
    assert_raises(Mio::Chats::Error) { @chats.choose("other", "exa", speaker_name: "Emma") }
    rec = @chats.choose(call["id"], "exa", speaker_name: "Emma")
    assert_equal ["user", "", { "call" => call["id"], "response" => { "fields" => { "option" => "exa" } } }],
                 rec.values_at("role", "content", "hidden_from_models")
    assert_equal "queued", @db.jobs.status(session) # woken
    assert_equal [call["id"]], Mio::Records.open_calls(@db.session_records([session])).map { _1["id"] } # no result yet
    assert_raises(Mio::Chats::Error) { @chats.choose(call["id"], "tavily", speaker_name: "Ken") } # once

    goes_on = FakeLLM.new(answer("Exa it is."))
    assert_equal "Exa it is.", agent(goes_on).run(claim)
    result = @db.session_records([session]).find { _1["role"] == "tool" }
    assert_equal [call["id"], "ask_choice", "Emma chose exa."], [*result.values_at("tool_call_id", "name"), result["content"].lines.first.chomp]
    assert_includes result["content"], "For the users: they chose it themselves"
    assert_equal %w[system user assistant tool], goes_on.requests.first[:messages].map { _1["role"] }
    assert_equal "Emma chose exa.", goes_on.requests.first[:messages].last["content"].lines.first.chomp
  end

  # Options given as a JSON string are recorded as a list, so the app is
  # shown them and the users can choose one.
  def test_ask_choice_options_in_a_string_are_recorded_as_a_list
    say(@chats, "Set it up?")
    agent(FakeLLM.new(tool_call("ask_choice", CHOICE.merge("options" => JSON.generate(CHOICE["options"]))))).run(claim)
    call = call_of(@db.session_records([session])[1])
    assert_equal CHOICE["options"], call.dig("function", "arguments", "options")
    assert_equal CHOICE["options"], @tools.request(call["id"])["options"]
    assert_equal "user", @chats.choose(call["id"], "exa", speaker_name: "Emma")["role"]
  end

  # Writing instead of choosing answers it too: the call gets NOT_CHOSEN
  # (a Tool Result, as every call has), then the message is read.
  def test_a_message_instead_of_a_choice_closes_it
    say(@chats, "Set it up?")
    agent(FakeLLM.new(tool_call("ask_choice", CHOICE))).run(claim)
    assert_equal "waiting", rest
    say(@chats, "Actually, never mind")
    assert_equal "queued", @db.jobs.status(session)
    llm = FakeLLM.new(answer("All right."))
    agent(llm).run(claim)
    roles = @db.session_records([session]).map { [_1["role"], _1["content"]] }
    assert_equal ["tool", Mio::Tools::NOT_CHOSEN], roles[3]
    # Sent in the order a model takes it: the call, its result, then the message.
    assert_equal %w[system user assistant tool user], llm.requests.first[:messages].map { _1["role"] }
    assert_raises(Mio::Chats::Error) { @chats.choose(call_of(@db.session_records([session])[1])["id"], "exa") }
  end

  # Events wait while the users choose: nothing may come between the call
  # and its result. The chat waits for the choice, and is not woken again
  # and again by them.
  def test_events_wait_while_the_users_choose
    say(@chats, "Set it up?")
    agent(FakeLLM.new(tool_call("ask_choice", CHOICE))).run(job = claim)
    @chats.post_event("task_finished", { "task" => 1, "status" => "done" })
    assert_nil agent(FakeLLM.new).run(job) # woken by the event: nothing to do yet, no model call
    assert_equal %w[user assistant], @db.session_records([session]).map { _1["role"] }
    choice = Mio::Records.open_calls(@db.session_records([session])).first
    assert_equal "waiting", rest # the event does not queue it
    @chats.choose(choice["id"], "tavily")
    llm = FakeLLM.new(answer("Tavily, then."), answer(Mio::Prompts::NOTHING_TO_SAY))
    agent(llm).run(claim)
    # The choice kept, its result, then the event, then the answer.
    roles = @db.session_records([session]).map { [_1["role"], _1["name"]] }
    assert_equal [["user", nil], ["assistant", nil], ["user", nil], ["tool", "ask_choice"], ["assistant", nil], ["tool", "fetch_events"],
                  ["assistant", nil]],
                 roles
    assert_equal %w[system user assistant tool assistant tool], llm.requests.last[:messages].map { _1["role"] }
  end

  # Only the chat asks; a call that is not whole gets an error at once.
  def test_ask_choice_is_checked
    chat = { mindset: "chat" }
    assert_equal Mio::Tools::AWAIT, @tools.call("ask_choice", CHOICE, chat)
    {
      CHOICE.merge("question" => " ") => "question is empty",
      CHOICE.merge("options" => CHOICE["options"].first(1)) => "a list of 2 to",
      CHOICE.merge("options" => [{ "name" => "A b", "label" => "x" }, { "name" => "c", "label" => "y" }]) => "each needs a name",
      CHOICE.merge("options" => [{ "name" => "a" }, { "name" => "c", "label" => "y" }]) => "each needs a name",
      CHOICE.merge("options" => [{ "name" => "a", "label" => "x" }, { "name" => "a", "label" => "y" }]) => "must differ",
      CHOICE.merge("recommended" => "brave") => "recommended",
    }.each { |args, why| assert_includes @tools.call("ask_choice", args, chat), why }
    other = Mio::Mindsets::Mindset.new(name: "other", tools: %w[reply ask_choice])
    assert_includes @tools.call("ask_choice", CHOICE, { mindset: other }), "only in the chat"
    # In a chat's turn, the error is its result, and the turn goes on.
    say(@chats, "Set it up?")
    llm = FakeLLM.new(tool_call("ask_choice", CHOICE.merge("options" => [])), answer("Never mind."))
    assert_equal "Never mind.", agent(llm).run(claim)
  end
end
