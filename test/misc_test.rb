require_relative "test_helper"
require "rack/mock"

class MiscTest < Minitest::Test
  include TestHelpers

  def test_url_extract_and_normalize
    # The full-width 。 and （） stay: a URL ends at Japanese punctuation.
    text = "look https://Example.COM/a?b=1#frag 。and（https://x.jp）and http://y.jp/p."
    assert_equal ["https://example.com/a?b=1", "https://x.jp/", "http://y.jp/p"], Mio::URLs.extract(text)
    assert_nil Mio::URLs.normalize("javascript:alert(1)")
  end

  def test_persona_front_matter
    p = persona
    assert_equal "Testy", p.name
    assert_equal "Got it", p.ack
    assert_equal "You are Testy.", p.body
  end

  def test_persona_file_is_optional
    p = Mio::Persona.load(File.join(Dir.tmpdir, "no-such-persona-#{rand(1 << 32)}.md"))
    assert_nil p.name
    assert_empty p.body
    refute_empty p.ack
    refute_empty p.error_message
  end

  def test_no_persona_adds_nothing_to_the_system_prompt
    rules = format(Mio::Agent::RULES, chars: 80, max: 160)
    plain = Mio::Mindsets::Mindset.new(name: "plain") # no prompt of its own
    none = Mio::Agent.new(db: nil, llm: nil, tools: nil, persona: Mio::Persona.new(""), config: default_config).system_prompt(plain)
    assert_equal "#{Mio::Agent::SELF.strip}\n\n#{rules}", none
    some = Mio::Agent.new(db: nil, llm: nil, tools: nil, persona: persona, config: default_config).system_prompt(plain)
    assert_equal "#{Mio::Agent::SELF.strip}\n\n#{Mio::Agent::CHARACTER}You are Testy.\n\n#{rules}", some
    # The chat Mindset's own prompt goes between how it works and the
    # character, then its skills, each with when to use it (a Mindset
    # without load_skill, as plain above, has none).
    chat = Mio::Agent.new(db: nil, llm: nil, tools: nil, persona: persona, config: default_config).system_prompt("chat")
    skills = "#{Mio::Agent::SKILLS}#{Mio::Skills.list.map { "- #{_1}: #{_2}" }.join("\n")}"
    assert_includes skills, "- can-mio-do-this: When the user asks whether Mio can do something"
    assert_equal "#{Mio::Agent::SELF.strip}\n\n#{Mio::Mindsets::CHAT.prompt}\n\n#{skills}\n\n#{Mio::Agent::CHARACTER}You are Testy.\n\n#{rules}", chat
  end

  # No ack: that it was received is the chat's state, in the status.
  def test_post_message_goes_to_the_chat_and_pasted_urls_count
    db = Mio::DB.new(":memory:")
    hub = Mio::Hub.new
    sub = hub.subscribe
    worker = Struct.new(:woken) { def wake = self.woken = true; def publish_status; end }.new
    app = signed_in_app(db: db, hub: hub, worker: worker, persona: persona)
    env = Rack::MockRequest.env_for("/api/messages", method: "POST", input: JSON.generate(content: "https://ex.com/x read this"))
    status, _, body = app.call(env)
    assert_equal 201, status
    res = JSON.parse(body.join)
    user = db.user_named("Emma")
    rec = res["record"]
    assert_equal ["user", "Emma", user["id"]], rec.values_at("role", "speaker_name", "user_id")
    refute rec.key?("origin")
    refute rec.key?("speaker")
    assert worker.woken
    assert_equal 1, db.jobs.counts["queued"]
    get = ->(p) { JSON.parse(app.call(Rack::MockRequest.env_for(p))[2].join) }
    assert_equal({ "session" => rec["session_id"], "state" => "queued", "through" => rec["id"] }, get.("/api/status")["chat"])
    id = rec["id"]
    assert_equal id, db.url_source("https://ex.com/x", message_id: id)
    assert_equal id, db.url_source("https://EX.com/x#frag", message_id: id)
    assert_nil db.url_source("https://ex.com/y", message_id: id)
    assert_nil db.url_source("https://ex.com/", message_id: id)
    assert_nil db.url_source("javascript:alert(1)", message_id: id)
    later = Mio::ID.new
    assert_nil db.url_source("https://ex.com/x", message_id: later, from: later) # outside the range
    assert_equal ["record", id], sub.pop.then { [_1[0], _1[1]["id"]] }
    assert sub.empty?
  end

  # The chat's ask_choice is answered by POST /api/choices: the choice is
  # kept in the chat (a user record with nothing said, the choice hidden
  # from models), and the chat is woken to go on from it. The call's result
  # is its tool's to give.
  def test_post_choice_answers_the_chats_ask_choice
    db = Mio::DB.new(":memory:")
    worker = Struct.new(:woken) { def wake = self.woken = true; def publish_status; end }.new
    # One chat for the App and the Tools, as Mio.boot makes it.
    chats = Mio::Chats.new(db: db, sessions: Mio::Sessions.new(db: db), on_input: -> { worker.wake })
    app = signed_in_app(db: db, hub: Mio::Hub.new, worker: worker, persona: persona, chats: chats,
                        tools: Mio::Tools.new(db: db, chats: chats))
    post = lambda do |path, body|
      status, _, res = app.call(Rack::MockRequest.env_for(path, method: "POST", input: JSON.generate(body)))
      [status, JSON.parse(res.join)]
    end
    get = ->(path) { app.call(Rack::MockRequest.env_for(path)).then { [_1[0], JSON.parse(_1[2].join)] } }
    post.("/api/messages", { content: "Set it up?" })
    job = db.jobs.claim
    options = [{ "name" => "tavily", "label" => "Tavily" }, { "name" => "exa", "label" => "Exa" }]
    call = { "id" => "c1", "function" => { "name" => "ask_choice", "arguments" => { "question" => "Which?", "options" => options } } }
    db.add_record(session_id: job["session"], role: "assistant", content: "", tool_calls: [call])
    db.jobs.rest(job["session"]) { Mio::Records.input_left?(db.session_records([job["session"]])) }
    assert_nil db.jobs.get(job["session"]) # it waits for the choice
    worker.woken = false
    # What it asks, for the app to draw (Tool's request).
    assert_equal [200, { "request" => { "tool_call_id" => "c1", "task" => nil, "kind" => "choice", "question" => "Which?",
                                        "options" => options } }], get.("/api/requests/c1")
    assert_equal 404, get.("/api/requests/c2")[0]

    assert_equal 422, post.("/api/choices", { tool_call_id: "c1", choice: "brave" })[0]
    assert_equal 409, post.("/api/choices", { tool_call_id: "c2", choice: "exa" })[0]
    status, res = post.("/api/choices", { tool_call_id: "c1", choice: "exa" })
    assert_equal 201, status
    assert_equal ["user", "", "Emma", { "call" => "c1", "response" => { "fields" => { "option" => "exa" } } }],
                 res["record"].values_at("role", "content", "speaker_name", "hidden_from_models")
    assert_equal "c1", Mio::Records.open_calls(db.session_records([job["session"]])).first["id"] # no result written
    assert worker.woken
    assert_equal "queued", db.jobs.status(job["session"])
    assert_equal 409, post.("/api/choices", { tool_call_id: "c1", choice: "tavily" })[0] # answered already
    assert_equal 404, get.("/api/requests/c1")[0] # it asks no more
  end

  # The chat's records: the latest, after an id, or one session's (any kind).
  def test_records_api
    db = Mio::DB.new(":memory:")
    app = signed_in_app(db: db, hub: Mio::Hub.new, worker: nil, persona: persona)
    chats = chats_for(db)
    first = exchange(db, chats, "Hi", "Hello")
    verdict = db.add_task(content: { "question" => "q" })["session_id"] # a task's session: not the chat's
    db.add_record(session_id: verdict, role: "user", content: "a document")
    last = say(chats, "Bye")
    get = ->(p) { JSON.parse(app.call(Rack::MockRequest.env_for(p))[2].join)["records"] }
    assert_equal %w[Hi Hello Bye], get.("/api/records").map { _1["content"] } # chat sessions only
    assert_equal %w[Hello Bye], get.("/api/records?after=#{first["id"]}").map { _1["content"] }
    assert_equal %w[Bye], get.("/api/records?limit=1").map { _1["content"] }
    assert_equal ["a document"], get.("/api/records?session=#{verdict}").map { _1["content"] }
    assert_equal Mio::Records::KEYS, get.("/api/records").first.keys
    assert_equal last["id"], get.("/api/records").last["id"]
    # What a record hides from models is the users' own: their apps get it.
    db.add_record(session_id: last["session_id"], role: "tool", tool_call_id: "c", name: "t", content: "done",
                  hidden_from_models: { "text" => "theirs" })
    assert_equal [nil, { "text" => "theirs" }], get.("/api/records?limit=2").map { _1["hidden_from_models"] }
  end

  def test_tasks_and_status_api
    db = Mio::DB.new(":memory:")
    a = db.add_task(content: { "question" => "First" }, url_sources: { "https://ex.com/" => 1 })
    b = db.add_task(content: { "question" => "Weather", "urls" => ["https://ex.com/"] })
    app = signed_in_app(db: db, hub: Mio::Hub.new, worker: nil, persona: persona)
    get = ->(p) { JSON.parse(app.call(Rack::MockRequest.env_for(p))[2].join) }

    tasks = get.("/api/tasks")["tasks"]
    assert_equal [b["id"], a["id"]], tasks.map { _1["id"] }
    assert_equal ["Weather", "queued", ["https://ex.com/"]], tasks[0].values_at("question", "status", "urls")
    assert_equal ["First", []], tasks[1].values_at("question", "urls")
    refute tasks.any? { _1.key?("url_sources") || _1.key?("content") || _1.key?("history") || _1.key?("scope") || _1.key?("cleansed") }
    refute tasks.any? { _1.key?("document") || _1.key?("document_title") } # nothing sets a task's document

    status = get.("/api/status")
    assert_equal %w[tasks usage chat], status.keys
    assert_nil status["chat"] # no chat alive
    assert_equal [[b["id"], "queued", b["session_id"], 0], [a["id"], "queued", a["session_id"], 0]],
                 status["tasks"].map { _1.values_at("id", "status", "session_id", "inferences") }
    assert_equal Mio::App::RECENT_TASK_KEYS, status["tasks"].first.keys
  end

  def test_duration
    assert_equal "0m", Mio::Agent.duration(0)
    assert_equal "59m", Mio::Agent.duration(59)
    assert_equal "2h", Mio::Agent.duration(120)
    assert_equal "1d 1h 30m", Mio::Agent.duration(1530)
  end
end
