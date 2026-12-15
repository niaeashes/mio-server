require_relative "test_helper"

class AgentTest < Minitest::Test
  include TestHelpers

  def setup
    @db = Mio::DB.new(":memory:")
    @tools = Mio::Tools.new(db: @db)
    @statuses = []
  end

  def agent(llm, config: default_config) = Mio::Agent.new(db: @db, llm: llm, tools: @tools, persona: persona, config: config, on_status: ->(s) { @statuses << s })

  # One user message and the reply to it.
  def turn(text, reply, speaker_name: "Emma")
    u = @db.add_message(role: "user", content: text, speaker: "a@example.com", speaker_name: speaker_name)
    @db.add_message(role: "assistant", content: reply, reply_to: u["id"])
    u
  end

  def enqueue(text)
    msg = @db.add_message(role: "user", content: text, speaker: "a@example.com")
    @db.enqueue(msg["id"])
    msg
  end

  # One session: tools until the model answers; that answer is the reply.
  def test_tools_then_the_answer_is_the_reply
    turn("The dog's name is Pochi", "Cute")
    msg = enqueue("What was the dog's name we talked about?")
    @db.set_meta("history_start_id", msg["id"])
    llm = FakeLLM.new(
      tool_call("search_history", { "query" => "dog" }),
      tool_call("read_history", {}),
      answer("Pochi it is, indeed."),
    )
    job = @db.claim_job
    assert_equal "Pochi it is, indeed.", agent(llm).run(job)

    assert_equal [true, true, true], llm.requests.map { _1[:think] } # no second pass
    # Same system prompt and tools in every request.
    assert_equal 1, llm.requests.map { _1[:messages].first }.uniq.size
    assert llm.requests.all? { _1[:tools] == Mio::Tools::DEFINITIONS }
    # The persona's voice and the length are asked for up front, in the system prompt.
    assert_includes llm.requests.first[:messages].first["content"], "Reply in your own voice, as yourself. About 80 characters; at most 160."
    assert_includes @statuses, "Searching earlier conversation"
    # The current time goes in the user message, not the system prompt.
    assert_match(/\[\d{4}-\d\d-\d\d\(\w{3}\) \d\d:\d\d\]\nWhat was the dog/, llm.requests.first[:messages].last["content"])
  end

  def test_inside_has_no_web_tools
    names = ->(defs) { defs.map { _1.dig(:function, :name) } }
    [false, true].each do |tainted|
      refute_includes names.(@tools.definitions("assistant", tainted:)), "web_search"
      refute_includes names.(@tools.definitions("assistant", tainted:)), "web_fetch"
    end
    assert_includes names.(@tools.definitions("assistant")), "create_task"
    assert_includes @tools.call("web_search", { "query" => "x" }), "unknown tool"
    refute_match(/web_search|web_fetch/, Mio::Agent::RULES)
  end

  def test_resumes_from_checkpoint
    enqueue("Look it up")
    job = @db.claim_job
    crashing = FakeLLM.new(tool_call("read_history", {})) # dies on the 2nd call
    assert_raises(RuntimeError) { agent(crashing).run(job) }

    @db.requeue_running
    job = @db.claim_job
    assert_equal 1, job["state"]["steps"]
    resumed = FakeLLM.new(answer("Final"))
    assert_equal "Final", agent(resumed).run(job)
    assert_equal "tool", resumed.requests.first[:messages].last["role"]
  end

  def test_history_pairs_replies_with_their_messages
    m1 = enqueue("First")
    m2 = enqueue("Second")
    @db.add_message(role: "assistant", kind: "ack", content: "Got it", reply_to: m1["id"])
    @db.add_message(role: "assistant", content: "Reply 1", reply_to: m1["id"])
    m3 = enqueue("Third")
    history = @db.history_turns(before: m3["id"])
    assert_equal [["First", "Reply 1"], ["Second"]], history.map { |t| t.map { _1["content"] } }
    # Job 2 runs after reply 1 exists, so it sees it.
    assert_equal ["First", "Reply 1"], @db.history_turns(before: m2["id"]).flatten.map { _1["content"] }
    assert_equal ["Second"], @db.history_turns(before: m3["id"], limit: 1).flatten.map { _1["content"] }
  end

  def test_window_jumps_and_notes_older_turns
    turn_tokens = Mio::Agent.estimate_tokens("[2026-12-12(Sat) 14:03]\n#{"a" * 80}") + Mio::Agent.estimate_tokens("b" * 80)
    # budget = 1.5 turns, so the window holds up to 3 turns and is cut back to 1.
    cfg = Mio::Config.new(config_values(agent: { history_tokens: (turn_tokens * 3 + 1) / 2 }))
    a = agent(FakeLLM.new, config: cfg)
    3.times { turn("a" * 80, "b" * 80) }
    probe = ->() { { "id" => 10_000 } } # a message after everything else

    start, turns = a.history_window(probe.call)
    assert_equal [0, 3], [start, turns.size] # 3 turns fit in 2x

    turn("a" * 80, "b" * 80) # t4: 4 turns > 2x -> cut back to the budget (1 turn)
    start, turns = a.history_window(probe.call)
    assert_equal 1, turns.size
    t4_id = start
    assert_equal t4_id.to_s, @db.meta("history_start_id")

    turn("a" * 80, "b" * 80) # t5: the window grows again from t4 instead of sliding
    start, turns = a.history_window(probe.call)
    assert_equal [t4_id, 2], [start, turns.size]

    enqueue("That thing earlier")
    llm = FakeLLM.new(answer("Draft"), answer("Final"))
    agent(llm, config: cfg).run(@db.claim_job)
    sent = llm.requests.first[:messages]
    assert_equal 1 + 4 + 1, sent.size # system, t4 and t5 (2 messages each), latest
    assert_match(/\A\(There are 3 exchanges before this conversation\. The oldest is from \d{4}-\d\d-\d\d\..*\)\n\[.*\]\nThat thing earlier\z/, sent.last["content"])
    assert_equal t4_id, @db.meta("history_start_id").to_i
  end

  def test_no_note_without_older_turns
    turn("Hello", "Hello!")
    enqueue("How are you?")
    llm = FakeLLM.new(answer("a"), answer("b"))
    agent(llm).run(@db.claim_job)
    assert_match(/\A\[\d{4}-\d\d-\d\d\(\w{3}\) \d\d:\d\d\]\nHow are you\?\z/, llm.requests.first[:messages].last["content"])
  end

  # --- facts -------------------------------------------------------------------

  def test_rules_ask_for_facts
    assert Mio::Agent::RULES.start_with?("# On facts\n")
    assert_includes Mio::Agent::RULES, "Apart from the tools, nothing else is working for you"
    enqueue("Hi")
    llm = FakeLLM.new(answer("Hello"))
    agent(llm).run(@db.claim_job)
    # How it works comes first, before the persona.
    assert llm.requests.first[:messages].first["content"].start_with?("# How you work\n")
    assert_includes Mio::Agent::SELF, '"looking it up" or "taking care of it" means registering a task'
  end

  def test_replies_keep_what_their_job_did_and_the_history_shows_it
    cleanser = Mio::Privacy::Cleanser.new(rules: Mio::Privacy::Rules.new, llm: FakeLLM.new(answer('{"verdict":"ok"}')))
    tools = Mio::Tools.new(db: @db, task_desk: Mio::TaskDesk.new(db: @db, cleanser: cleanser))
    a = Mio::Agent.new(db: @db, llm: nil, tools: tools, persona: persona, config: default_config)
    ask = enqueue("Will it rain tomorrow?")
    llm = FakeLLM.new(tool_call("read_history", {}), tool_call("create_task", { "question" => "Rain forecast for Tokyo tomorrow" }),
                         answer("I'll look into it!"))
    a.instance_variable_set(:@llm, llm)
    worker = Mio::Worker.new(db: @db, agent_factory: ->(_) { a }, hub: Mio::Hub.new, persona: persona, logger: Logger.new(File::NULL))
    worker.send(:run, @db.claim_job)
    reply = @db.messages.select { _1["kind"] == "chat" }.last
    actions = JSON.parse(reply["actions"])
    assert_equal ["create_task"], actions.map { _1["name"] } # read_history is not kept
    assert_equal({ "question" => "Rain forecast for Tokyo tomorrow" }, actions[0]["arguments"])
    assert_match(/Created research task/, actions[0]["result"])

    # The next job sees the call, its result, then the reply.
    thanks = enqueue("Thanks")
    build = -> { a.send(:initial_state, thanks)["messages"] }
    msgs = build.call
    assert_equal %w[user assistant tool assistant user], msgs.map { _1["role"] }
    assert_equal "create_task", msgs[1]["tool_calls"][0]["function"]["name"]
    assert_equal actions[0]["id"], msgs[1]["tool_calls"][0]["id"]
    assert_equal actions[0]["id"], msgs[2]["tool_call_id"]
    assert_equal actions[0]["result"], msgs[2]["content"]
    assert_equal "I'll look into it!", msgs[3]["content"]
    assert_equal JSON.generate(msgs[0..3]), JSON.generate(build.call[0..3]) # same bytes every time
    assert_equal ask["id"], reply["reply_to"]
  end

  def test_old_replies_without_actions_are_as_before
    turn("Hi", "Hi!")
    a = agent(nil)
    assert_equal [{ "role" => "assistant", "content" => "Hi!" }], a.llm_messages(@db.messages.last)
    assert_equal [{ "role" => "assistant", "content" => "x" }], a.llm_messages({ "role" => "assistant", "content" => "x", "actions" => "{broken" })
  end

  def test_actions_count_toward_the_window
    cfg = Mio::Config.new(config_values(agent: { history_tokens: 100 }))
    u = @db.add_message(role: "user", content: "a")
    @db.add_message(role: "assistant", content: "b", reply_to: u["id"],
                    actions: [{ "id" => "c", "name" => "request_research", "arguments" => {}, "result" => "a" * 1800 }])
    start, turns = agent(nil, config: cfg).history_window({ "id" => 10_000 })
    assert_empty turns # 450 tokens of results > 2x the budget: cut
    assert_equal 10_000, start
  end

  def test_how_things_stand_is_asked_with_status_not_told_in_the_message
    @db.add_task(scope: "external", kind: "research", proposed: { "question" => "Tomorrow's weather in Tokyo" }, origin: "chat")
    assert_includes Mio::Agent::RULES, "check with status before saying"
    refute_includes Mio::Agent::RULES, "Research status"
    turn("Hi", "Hi!")
    enqueue("Is any research queued?")
    llm = FakeLLM.new(tool_call("status", {}), answer("There's 1!"))
    agent(llm).run(@db.claim_job(outside: false))
    sent = llm.requests.first[:messages]
    assert sent.none? { _1["content"].to_s.include?("Research status") }
    refute_includes sent.last["content"], "Tomorrow's weather in Tokyo"
    # Asked, it is told.
    assert_includes llm.requests[1][:messages].last["content"], "\"Tomorrow's weather in Tokyo (still a proposal; not sent outside)\""
    assert_includes @statuses, "Checking the records"
  end

  def test_history_tools_only_see_before_the_window
    t1 = turn("Let's take next week's trip to LA", "LA, nice")
    @db.add_message(role: "assistant", kind: "ack", content: "LA, got it", reply_to: t1["id"])
    t2 = turn("Curry rice tonight", "Sounds good")
    t3 = turn("Find a hotel in LA", "Will do") # inside the visible window
    ctx = { before: t3["id"] }

    out = @tools.call("read_history", {}, ctx)
    assert_includes out, "##{t1["id"]} "
    assert_match(/##{t1["id"]} \d{4}-\d\d-\d\d\(\w{3}\) \d\d:\d\d Emma: Let's take next week's trip/, out)
    assert_includes out, "Assistant: LA, nice" # no assistant name given to Tools
    refute_includes out, "hotel"
    refute_includes out, "got it"

    out = @tools.call("read_history", JSON.generate("before_id" => 9999, "n" => 1), ctx) # clamped to the window
    assert_includes out, "Curry rice"
    refute_includes out, "trip"
    assert_includes out, "1 more before these"
    out = @tools.call("read_history", { "before_id" => t2["id"] }, ctx)
    assert_includes out, "trip"
    assert_includes out, "nothing before these"
    assert_equal "There is no conversation before this.", @tools.call("read_history", { "before_id" => t1["id"] }, ctx)

    out = @tools.call("search_history", { "query" => "LA" }, ctx) # 2 chars: LIKE
    assert_includes out, "Found 2"
    assert_includes out, "LA, nice"
    refute_includes out, "hotel"
    refute_includes out, "got it"
    out = @tools.call("search_history", { "query" => "curry" }, ctx) # 3+ chars: FTS5 trigram
    assert_includes out, "##{t2["id"]} "
    out = @tools.call("search_history", { "query" => "curry　trip" }, ctx) # a full-width space separates terms too
    assert_includes out, "Curry rice"
    assert_includes out, "trip"
    assert_includes @tools.call("search_history", { "query" => "sushi" }, ctx), "was found"
    assert_includes @tools.call("search_history", { "query" => %("100%_ OR) }, ctx), "was found"
  end

  def test_model_reads_history_with_the_window_as_limit
    turn("The dog's name is Pochi", "Cute name")
    msg = enqueue("What was the dog's name we talked about?")
    @db.set_meta("history_start_id", msg["id"]) # everything before it is outside the window
    llm = FakeLLM.new(tool_call("search_history", { "query" => "dog" }), answer("Pochi!"))
    assert_equal "Pochi!", agent(llm).run(@db.claim_job)
    assert_includes llm.requests[1][:messages].last["content"], "The dog's name is Pochi"
    assert_includes @statuses, "Searching earlier conversation"
  end

  def test_fts_backfills_an_existing_database
    Dir.mktmpdir do |dir|
      path = File.join(dir, "x.sqlite3")
      db = Mio::DB.new(path)
      db.add_message(role: "user", content: "I want to go to Hokkaido")
      raw = SQLite3::Database.new(path)
      raw.execute("DROP TABLE messages_fts") # as if created before the index existed
      raw.close
      db = Mio::DB.new(path)
      assert_equal 1, db.search_messages(["Hokkaido"], before: 100, limit: 10).size
    end
  end

  def test_an_empty_answer_still_replies
    enqueue("Hi")
    assert_equal "I could not come up with a proper answer.", agent(FakeLLM.new(answer(""))).run(@db.claim_job)
  end
end
