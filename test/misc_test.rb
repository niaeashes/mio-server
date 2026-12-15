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
    none = Mio::Agent.new(db: nil, ollama: nil, tools: nil, persona: Mio::Persona.new(""), config: default_config).system_prompt
    assert_equal "#{Mio::Agent::SELF}\n\n#{rules}", none
    some = Mio::Agent.new(db: nil, ollama: nil, tools: nil, persona: persona, config: default_config).system_prompt
    assert_equal "#{Mio::Agent::SELF}\nYou are Testy.\n\n#{rules}", some
  end

  def test_post_message_acks_enqueues_and_pasted_urls_count
    db = Mio::DB.new(":memory:")
    hub = Mio::Hub.new
    sub = hub.subscribe
    worker = Struct.new(:woken) { def wake = self.woken = true; def publish_status; end }.new
    app = signed_in_app(db: db, hub: hub, worker: worker, persona: persona)
    env = Rack::MockRequest.env_for("/api/messages", method: "POST", input: JSON.generate(content: "https://ex.com/x read this"))
    status, _, body = app.call(env)
    assert_equal 201, status
    res = JSON.parse(body.join)
    assert_equal "Got it", res["ack"]["content"]
    user = db.user_named("Emma")
    assert_equal ["user:#{user["id"]}", "Emma", user["id"]], res["message"].values_at("speaker", "speaker_name", "user_id")
    assert worker.woken
    assert_equal 1, db.queued_count
    id = res["message"]["id"]
    assert_equal id, db.url_source("https://ex.com/x", message_id: id)
    assert_equal id, db.url_source("https://EX.com/x#frag", message_id: id)
    assert_nil db.url_source("https://ex.com/y", message_id: id)
    assert_nil db.url_source("https://ex.com/", message_id: id)
    assert_nil db.url_source("javascript:alert(1)", message_id: id)
    assert_nil db.url_source("https://ex.com/x", message_id: id + 1, from: id + 1) # outside the range
    assert_equal %w[message message], [sub.pop[0], sub.pop[0]]
  end

  def test_tasks_and_status_api
    Dir.mktmpdir do |dir|
      db = Mio::DB.new(":memory:")
      a = db.add_task(scope: "external", kind: "research", proposed: { "question" => "Still proposed" }, origin: "chat",
                      requested_by: "Emma", url_sources: { "https://ex.com/" => 1 })
      b = db.add_task(scope: "external", kind: "research", proposed: { "question" => "Original" }, origin: "chat")
      db.cleanse_task(b["id"], { "question" => "Weather", "queries" => ["Tokyo weather"], "urls" => [] })
      r = Mio::TaskDesk.new(db: db).schedule(at: (Time.now + 3600).iso8601, text: "Take an umbrella", repeat: "daily", origin: "chat")
      path = File.join(dir, "heartbeat.md")
      File.write(path, "- Check the schedule\n")
      app = signed_in_app(db: db, hub: Mio::Hub.new, worker: nil, persona: persona,
                          heartbeat_items: Mio::Heartbeat::Items.new(path))
      get = ->(p) { JSON.parse(app.call(Rack::MockRequest.env_for(p))[2].join) }

      tasks = get.("/api/tasks")["tasks"]
      assert_equal [r["id"], b["id"], a["id"]], tasks.map { _1["id"] }
      # A scheduled todo task; its text is its question.
      assert_equal ["todo", "scheduled", "Take an umbrella", "daily", "tell", r["due_at"]],
                   tasks[0].values_at("kind", "status", "question", "repeat", "tell", "due_at")
      assert_equal ["Weather", "cleansed", ["Tokyo weather"], true], tasks[1].values_at("question", "status", "queries", "cleansed")
      assert_equal ["Still proposed", false, "Emma"], tasks[2].values_at("question", "cleansed", "requested_by")
      refute tasks.any? { _1.key?("url_sources") || _1.key?("proposed") }
      assert_nil tasks[1]["document_title"]

      status = get.("/api/status")
      refute status.key?("reminders") # they are tasks
      assert_equal ["Check the schedule"], status["heartbeat"]
      assert_equal [], status["jobs"]
    end
  end
end
