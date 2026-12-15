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
    none = Mio::Agent.new(db: nil, llm: nil, tools: nil, persona: Mio::Persona.new(""), config: default_config).system_prompt("assistant")
    assert_equal "#{Mio::Agent::SELF.strip}\n\n#{rules}", none
    some = Mio::Agent.new(db: nil, llm: nil, tools: nil, persona: persona, config: default_config).system_prompt("assistant")
    assert_equal "#{Mio::Agent::SELF.strip}\n\n#{Mio::Agent::CHARACTER}You are Testy.\n\n#{rules}", some
    # The chat Mindset's own prompt goes between how it works and the character.
    chat = Mio::Agent.new(db: nil, llm: nil, tools: nil, persona: persona, config: default_config).system_prompt("chat")
    assert_equal "#{Mio::Agent::SELF.strip}\n\n#{Mio::Mindsets::CHAT.prompt}\n\n#{Mio::Agent::CHARACTER}You are Testy.\n\n#{rules}", chat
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
    assert_equal ["user", "family", "Emma", user["id"], false], rec.values_at("role", "origin", "speaker_name", "user_id", "silent")
    refute rec.key?("speaker")
    assert worker.woken
    assert_equal 1, db.queued_count
    get = ->(p) { JSON.parse(app.call(Rack::MockRequest.env_for(p))[2].join) }
    assert_equal({ "session" => rec["session_id"], "job" => 1, "state" => "queued", "through" => rec["id"] }, get.("/api/status")["chat"])
    id = rec["id"]
    assert_equal id, db.url_source("https://ex.com/x", message_id: id)
    assert_equal id, db.url_source("https://EX.com/x#frag", message_id: id)
    assert_nil db.url_source("https://ex.com/y", message_id: id)
    assert_nil db.url_source("https://ex.com/", message_id: id)
    assert_nil db.url_source("javascript:alert(1)", message_id: id)
    assert_nil db.url_source("https://ex.com/x", message_id: id + 1, from: id + 1) # outside the range
    assert_equal ["record", id], sub.pop.then { [_1[0], _1[1]["id"]] }
    assert sub.empty?
  end

  # A DB from before the records: the old messages stay as they were (not
  # read), sessions get their new columns, and the jobs of before (one per
  # family message, or telling a task's result) end without running.
  def test_a_db_from_before_the_records_opens
    Dir.mktmpdir do |dir|
      path = File.join(dir, "old.sqlite3")
      old = SQLite3::Database.new(path)
      old.execute_batch(<<~SQL)
        CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, role TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'chat', content TEXT NOT NULL, created_at TEXT NOT NULL);
        INSERT INTO messages (role, content, created_at) VALUES ('user', 'old hello', '2026-12-01T10:00:00.000+09:00');
        CREATE TABLE sessions (id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, started_at TEXT NOT NULL, start_message_id INTEGER, parent_id INTEGER, joined_into INTEGER);
        CREATE TABLE jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, message_id INTEGER NOT NULL, mindset TEXT NOT NULL, input TEXT, tainted INTEGER NOT NULL DEFAULT 0,
          answer_as TEXT NOT NULL DEFAULT 'reply', tell TEXT NOT NULL DEFAULT 'tell', reply_to INTEGER, status TEXT NOT NULL, state TEXT, payload TEXT,
          session INTEGER, error TEXT, created_at TEXT NOT NULL, started_at TEXT, finished_at TEXT);
        INSERT INTO jobs (message_id, mindset, status, created_at) VALUES (1, 'chat', 'queued', 'x');
        INSERT INTO jobs (message_id, mindset, input, status, created_at) VALUES (0, 'assistant', 'tell them', 'queued', 'x');
        INSERT INTO jobs (message_id, mindset, input, answer_as, status, created_at) VALUES (0, 'assistant', 'a document', 'verdict', 'queued', 'x');
        INSERT INTO jobs (message_id, mindset, status, created_at) VALUES (2, 'chat', 'failed', 'x');
      SQL
      old.close
      db = Mio::DB.new(path)
      assert_equal %w[failed failed queued failed], (1..4).map { db.job(_1)["status"] }
      assert_equal "verdict", db.claim_job(outside: false)["answer_as"] # the check still runs
      assert_nil db.latest_chat_job # none of them is a chat any more
      rec = say(chats_for(db), "new hello")
      assert db.session(rec["session_id"]).key?("continues")
      assert_equal ["new hello"], db.records.map { _1["content"] }
      assert_equal 1, db.instance_variable_get(:@db).get_first_value("SELECT COUNT(*) FROM messages") # left as it was
    end
  end

  # The chat's records: the latest, after an id, or one session's (any kind).
  def test_records_api
    db = Mio::DB.new(":memory:")
    app = signed_in_app(db: db, hub: Mio::Hub.new, worker: nil, persona: persona)
    chats = chats_for(db)
    first = exchange(db, chats, "Hi", "Hello")
    verdict = db.add_session(kind: "verdict")["id"]
    db.add_record(session_id: verdict, role: "user", origin: "system", content: "a document")
    last = say(chats, "Bye")
    get = ->(p) { JSON.parse(app.call(Rack::MockRequest.env_for(p))[2].join)["records"] }
    assert_equal %w[Hi Hello Bye], get.("/api/records").map { _1["content"] } # chat sessions only
    assert_equal %w[Hello Bye], get.("/api/records?after=#{first["id"]}").map { _1["content"] }
    assert_equal %w[Bye], get.("/api/records?limit=1").map { _1["content"] }
    assert_equal ["a document"], get.("/api/records?session=#{verdict}").map { _1["content"] }
    assert_equal Mio::Records::KEYS + ["silent"], get.("/api/records").first.keys
    assert_equal last["id"], get.("/api/records").last["id"]
  end

  def test_tasks_and_status_api
    db = Mio::DB.new(":memory:")
    a = db.add_task(scope: "external", kind: "research", proposed: { "question" => "Still proposed" }, origin: "chat",
                    requested_by: "Emma", url_sources: { "https://ex.com/" => 1 })
    b = db.add_task(scope: "external", kind: "research", proposed: { "question" => "Original" }, origin: "chat", tell: "tell")
    db.cleanse_task(b["id"], { "question" => "Weather", "queries" => ["Tokyo weather"], "urls" => [] })
    app = signed_in_app(db: db, hub: Mio::Hub.new, worker: nil, persona: persona)
    get = ->(p) { JSON.parse(app.call(Rack::MockRequest.env_for(p))[2].join) }

    tasks = get.("/api/tasks")["tasks"]
    assert_equal [b["id"], a["id"]], tasks.map { _1["id"] }
    assert_equal ["Weather", "cleansed", ["Tokyo weather"], true, "tell"], tasks[0].values_at("question", "status", "queries", "cleansed", "tell")
    assert_equal ["Still proposed", false, "Emma"], tasks[1].values_at("question", "cleansed", "requested_by")
    refute tasks.any? { _1.key?("url_sources") || _1.key?("proposed") || _1.key?("due_at") }
    assert_nil tasks[0]["document_title"]

    status = get.("/api/status")
    assert_equal %w[jobs usage chat], status.keys
    assert_nil status["chat"] # no chat alive
    assert_equal [], status["jobs"]
  end

  def test_duration
    assert_equal "0m", Mio::Agent.duration(0)
    assert_equal "59m", Mio::Agent.duration(59)
    assert_equal "2h", Mio::Agent.duration(120)
    assert_equal "1d 1h 30m", Mio::Agent.duration(1530)
  end
end
