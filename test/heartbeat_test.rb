require_relative "test_helper"

class HeartbeatTest < Minitest::Test
  include TestHelpers

  class FakeWorker
    attr_reader :woken

    def wake = @woken = true
    def publish_status; end
  end

  def setup
    @db = Mio::DB.new(":memory:")
    @dir = Dir.mktmpdir
    @path = File.join(@dir, "heartbeat.md")
    File.write(@path, "<!-- a private memo -->\n- Tell me if it rains\n")
    @cfg = config
    @worker = FakeWorker.new
    @tools = Mio::Tools.new(db: @db)
  end

  def teardown = FileUtils.rm_rf(@dir)

  def config(heartbeat: {}) = Mio::Config.new(config_values(heartbeat: { path: @path }.merge(heartbeat)))

  def heartbeat(config: @cfg) = Mio::Heartbeat.new(db: @db, worker: @worker, config: config)

  def at(hm) = Time.new(2026, 12, 12, *hm.split(":").map(&:to_i), 0, "+09:00")

  def agent(ollama) = Mio::Agent.new(db: @db, ollama: ollama, tools: @tools, persona: persona, config: @cfg)

  # A heartbeat job as the heartbeat makes it, with the checklist as it is now.
  def enqueue_heartbeat = @db.enqueue(0, input: Mio::Prompts.heartbeat(Mio::Heartbeat.checklist(@path)), tell: "tell_if")

  def test_quiet_hours
    assert Mio::Heartbeat.quiet?("22:00-07:00", at("23:30"))
    assert Mio::Heartbeat.quiet?("22:00-07:00", at("06:59"))
    refute Mio::Heartbeat.quiet?("22:00-07:00", at("07:00"))
    refute Mio::Heartbeat.quiet?("22:00-07:00", at("12:00"))
    assert Mio::Heartbeat.quiet?("12:00-13:00", at("12:30"))
    refute Mio::Heartbeat.quiet?("", at("03:00"))
  end

  def test_checklist_ignores_comments
    assert_equal "- Tell me if it rains", Mio::Heartbeat.checklist(@path)
    File.write(@path, "<!--\nExample:\n- Rain\n-->\n")
    assert_nil Mio::Heartbeat.checklist(@path)
    assert_nil Mio::Heartbeat.checklist(File.join(@dir, "none.md"))
  end

  def test_tick_waits_for_the_interval_and_the_family
    hb = heartbeat
    @db.set_meta(Mio::Heartbeat::META_KEY, at("08:00").iso8601)
    assert_equal :not_due, hb.tick(at("09:59"))
    assert_equal :quiet, hb.tick(at("22:30"))

    # Real clock from here (messages are stamped with it): no quiet hours, long due.
    @cfg = config(heartbeat: { quiet: "" })
    hb = heartbeat
    @db.set_meta(Mio::Heartbeat::META_KEY, (Time.now - 86_400).iso8601)
    msg = @db.add_message(role: "user", content: "Hi")
    @db.enqueue(msg["id"])
    assert_equal :busy, hb.tick(Time.now + 60 * 60)
    @db.finish_job(@db.claim_job["id"], status: "done")
    assert_equal :conversation, hb.tick(Time.now + 60) # family spoke a minute ago
    assert_equal :queued, hb.tick(Time.now + 31 * 60)  # postponed, not dropped
    assert @worker.woken
    job = @db.claim_job
    # Its input is the checklist as it is now; it is said only when there is something to tell.
    assert_equal ["assistant", 0, "tell_if", "reply"], job.values_at("mindset", "message_id", "tell", "answer_as")
    assert_includes job["input"], "- Tell me if it rains"
    assert_equal :not_due, hb.tick(Time.now + 32 * 60)
  end

  def test_empty_checklist_skips_inference
    File.write(@path, "<!-- nothing -->")
    @db.set_meta(Mio::Heartbeat::META_KEY, at("08:00").iso8601)
    assert_equal :empty, heartbeat.tick(at("10:00"))
    assert_equal 0, @db.queued_count
    assert_equal :not_due, heartbeat.tick(at("10:01"))
  end

  def test_first_boot_waits_a_full_interval_and_restarts_keep_the_schedule
    @cfg = config(heartbeat: { interval: 0 })
    assert_equal :off, heartbeat.tick(at("10:00"))
    @cfg = config
    Mio::Heartbeat.new(db: @db, worker: @worker, config: @cfg, clock: -> { at("10:00") }).start.stop # first boot
    assert_equal :not_due, heartbeat.tick(at("11:59"))
    Mio::Heartbeat.new(db: @db, worker: @worker, config: @cfg, clock: -> { at("11:00") }).start.stop # restart
    assert_equal :queued, heartbeat.tick(at("12:00"))
  end

  def test_silent_heartbeat_says_nothing
    enqueue_heartbeat
    ollama = FakeOllama.new(answer("NOTHING_TO_SAY"))
    assert_nil agent(ollama).run(@db.claim_job)
    assert_equal 1, ollama.requests.size
    prompt = ollama.requests.first[:messages].last["content"]
    assert_includes prompt, "heartbeat"
    assert_includes prompt, "- Tell me if it rains"
    refute_includes prompt, "memo"
  end

  def test_heartbeat_speaks_and_joins_the_history
    u = @db.add_message(role: "user", content: "Going out tomorrow")
    @db.add_message(role: "assistant", content: "Have a good time", reply_to: u["id"])
    enqueue_heartbeat
    ollama = FakeOllama.new(answer("Rain tomorrow, I'm afraid."))
    worker = Mio::Worker.new(db: @db, agent_factory: ->(_) { agent(ollama) }, hub: Mio::Hub.new, persona: persona,
                             logger: Logger.new(File::NULL))
    worker.send(:run, @db.claim_job)

    spoken = @db.messages.last
    assert_equal ["assistant", "chat", nil, "Rain tomorrow, I'm afraid."], spoken.values_at("role", "kind", "reply_to", "content")
    # The heartbeat saw the conversation, and its prompt was not stored.
    assert_equal ["Going out tomorrow", "Have a good time"], ollama.requests.first[:messages][1..2].map { _1["content"].lines.last }
    assert_equal 3, @db.messages.size

    # The next conversation sees what was said, in order.
    nxt = @db.add_message(role: "user", content: "Thanks")
    turns = @db.history_turns(before: nxt["id"])
    assert_equal [["Going out tomorrow", "Have a good time"], ["Rain tomorrow, I'm afraid."]], turns.map { |t| t.map { _1["content"] } }
    assert_includes @tools.call("search_history", { "query" => "afraid" }, { before: nxt["id"] }), "Rain tomorrow"
  end

  def test_items_keep_comments_and_other_lines
    File.write(@path, "<!--\n- An example item\n-->\n# To watch\n- Tell me if it rains\n")
    items = Mio::Heartbeat::Items.new(@path)
    assert_equal ["Tell me if it rains"], items.list
    items.add("  If stocks\ngo down  ")
    assert_equal ["Tell me if it rains", "If stocks go down"], items.list
    assert_equal "Tell me if it rains", items.remove(1)
    assert_equal "<!--\n- An example item\n-->\n# To watch\n- If stocks go down\n", File.read(@path)
    assert_raises(ArgumentError) { items.remove(5) }
    assert_raises(ArgumentError) { items.remove(0) }
    assert_raises(ArgumentError) { items.add("") }
    assert_raises(ArgumentError) { items.add("a" * 201) }
    fresh = Mio::Heartbeat::Items.new(File.join(@dir, "new.md"))
    fresh.add("First")
    assert_equal "- First\n", File.read(File.join(@dir, "new.md"))
  end

  def test_edit_heartbeat_tool
    File.write(@path, "<!-- description -->\n")
    tools = Mio::Tools.new(db: @db, heartbeat_items: Mio::Heartbeat::Items.new(@path))
    # It only edits; the list is in status.
    assert_includes tools.call("edit_heartbeat", {}), "with status"
    assert_includes tools.call("status", {}), "# Heartbeat checklist\n(empty; the heartbeat is stopped)"
    out = tools.call("edit_heartbeat", JSON.generate("add" => "If it looks like rain, say so in the morning"), { speaker: "Emma" })
    assert_equal "Added: If it looks like rain, say so in the morning (requested by Emma)", out
    assert_equal "- If it looks like rain, say so in the morning (requested by Emma)", Mio::Heartbeat.checklist(@path)
    assert_includes tools.call("status", {}), "edit_heartbeat's remove)\n1. If it looks like rain, say so in the morning (requested by Emma)"
    # A heartbeat cannot change its own checklist, but may read it.
    assert_includes tools.call("edit_heartbeat", { "remove" => 1 }, { message_id: 0 }), "Error"
    assert_includes tools.call("status", {}, { message_id: 0 }), "1. If it looks like rain"
    assert_includes tools.call("edit_heartbeat", { "remove" => "1" }), "Removed: If it looks like rain"
    assert_nil Mio::Heartbeat.checklist(@path)
    assert_includes tools.call("edit_heartbeat", { "remove" => 3 }), "Error: There is no item number 3"
  end

  def test_model_registers_a_heartbeat_item
    tools = Mio::Tools.new(db: @db, heartbeat_items: Mio::Heartbeat::Items.new(@path))
    msg = @db.add_message(role: "user", content: "Let me know if it looks like rain", speaker: "a@b", speaker_name: "Emma")
    @db.enqueue(msg["id"])
    ollama = FakeOllama.new(tool_call("edit_heartbeat", { "add" => "Report if rain looks likely" }), answer("Understood"))
    Mio::Agent.new(db: @db, ollama: ollama, tools: tools, persona: persona, config: @cfg).run(@db.claim_job)
    assert_includes File.read(@path), "- Report if rain looks likely (requested by Emma)"
  end

  # Jobs named a kind before they carried their input: a chat job replies to
  # its message, research runs outside; a waiting heartbeat is left to the
  # next one (Worker#adopt).
  def test_jobs_of_an_existing_database
    path = File.join(@dir, "old.sqlite3")
    raw = SQLite3::Database.new(path)
    raw.execute("CREATE TABLE jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, message_id INTEGER NOT NULL, kind TEXT NOT NULL DEFAULT 'chat', " \
                "status TEXT NOT NULL, state TEXT, error TEXT, created_at TEXT NOT NULL, started_at TEXT, finished_at TEXT)")
    raw.execute("INSERT INTO jobs (message_id, kind, status, created_at) VALUES (0, 'heartbeat', 'queued', '2026-12-01T00:00:00+09:00')")
    raw.execute("INSERT INTO jobs (message_id, kind, status, created_at) VALUES (1, 'chat', 'done', '2026-12-01T00:00:00+09:00')")
    raw.execute("INSERT INTO jobs (message_id, kind, status, created_at) VALUES (0, 'research', 'done', '2026-12-01T00:00:00+09:00')")
    raw.close
    db = Mio::DB.new(path)
    assert_equal ["assistant", 1, "reply"], db.job(2).values_at("mindset", "reply_to", "answer_as")
    assert_equal %w[research document], db.job(3).values_at("mindset", "answer_as")
    job = db.claim_job
    refute job.key?("kind")
    worker = Mio::Worker.new(db: db, agent_factory: ->(_) { flunk "no inference" }, hub: Mio::Hub.new, persona: persona,
                             logger: Logger.new(File::NULL))
    worker.send(:run, job)
    assert_equal "failed", db.job(1)["status"]
    db.enqueue(1)
    assert_equal ["assistant", 1], db.claim_job.values_at("mindset", "reply_to")
  end

  def test_failed_heartbeat_shows_nothing
    enqueue_heartbeat
    worker = Mio::Worker.new(db: @db, agent_factory: ->(_) { agent(FakeOllama.new) }, hub: Mio::Hub.new, persona: persona,
                             logger: Logger.new(File::NULL))
    worker.send(:run, @db.claim_job)
    assert_empty @db.messages
  end
end
