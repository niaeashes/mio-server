require_relative "test_helper"

class RemindersTest < Minitest::Test
  include TestHelpers

  class FakeWorker
    attr_reader :woken

    def wake = @woken = true
    def publish_status; end
  end

  def setup
    @db = Mio::DB.new(":memory:")
    @now = at("2026-12-12 10:00") # Saturday
    @reminders = Mio::Reminders.new(db: @db, clock: -> { @now })
    @tools = Mio::Tools.new(db: @db, reminders: @reminders)
    @cfg = Mio::Config.new(config_values(heartbeat: { interval: 0, quiet: "00:00-23:59", path: "/nonexistent" }))
    @worker = FakeWorker.new
  end

  def at(s) = Time.new(*s.split(/[- :]/).map(&:to_i), 0, "+09:00")

  def heartbeat = Mio::Heartbeat.new(db: @db, worker: @worker, config: @cfg, reminders: @reminders)

  def add(at, text = "Look up the weather and report it", repeat: nil, by: "Emma")
    @reminders.add(at: at, text: text, repeat: repeat, requested_by: by)
  end

  def queued_payloads
    jobs = []
    while (job = @db.claim_job)
      jobs << job
    end
    jobs.map { [_1["kind"], _1["payload"]] }
  end

  def test_parse_time
    assert_equal at("2026-12-13 07:00"), Mio::Reminders.parse_time("2026-12-13T07:00:00+09:00")
    assert_equal at("2026-12-13 07:00"), Mio::Reminders.parse_time("2026-12-13T07:00") # local, no seconds
    assert_equal at("2026-12-13 07:00"), Mio::Reminders.parse_time("2026-12-12T22:00:00Z")
    assert_equal at("2026-12-13 07:00"), Mio::Reminders.parse_time("2026-12-13 07:00:00.000+0900")
    assert_raises(ArgumentError) { Mio::Reminders.parse_time("tomorrow morning") }
    assert_raises(ArgumentError) { Mio::Reminders.parse_time("2026-13-40T07:00") }
  end

  def test_next_due
    sat = at("2026-12-12 07:00")
    assert_equal at("2026-12-13 07:00"), Mio::Reminders.next_due(sat, "daily")
    assert_equal at("2026-12-19 07:00"), Mio::Reminders.next_due(sat, "weekly")
    assert_equal at("2026-12-14 07:00"), Mio::Reminders.next_due(sat, "weekdays")
    assert_equal at("2026-12-14 07:00"), Mio::Reminders.first_due(sat, "weekdays")
    assert_equal at("2026-12-15 07:00"), Mio::Reminders.next_due(at("2026-12-14 07:00"), "weekdays")
    assert_equal at("2027-01-01 07:00"), Mio::Reminders.next_due(at("2026-12-31 07:00"), "daily")
  end

  def test_add_validates
    assert_raises(ArgumentError) { add("2026-12-12T09:59:00+09:00") } # past
    assert_raises(ArgumentError) { add("2026-12-13T07:00", "") }
    assert_raises(ArgumentError) { add("2026-12-13T07:00", "a" * 201) }
    assert_raises(ArgumentError) { add("2026-12-13T07:00", repeat: "0 7 * * *") }
    20.times { add("2026-12-13T07:00") }
    e = assert_raises(ArgumentError) { add("2026-12-13T07:00") }
    assert_includes e.message, "at most 20"
  end

  def test_edit_reminders_tool
    # It only edits; the list is in status.
    assert_includes @tools.call("edit_reminders", {}), "with status"
    out = @tools.call("edit_reminders", JSON.generate("add" => { "at" => "2026-12-14T07:30:00+09:00", "text" => "Say it is time to take out the trash", "repeat" => "weekdays" }),
                      { speaker: "Emma" })
    assert_equal "Registered: 2026-12-14(Mon) 07:30 weekdays Say it is time to take out the trash (requested by Emma)", out
    @tools.call("edit_reminders", { "add" => { "at" => "2026-12-13T07:00", "text" => "Look up the weather and report it" } })
    out = @tools.call("status", {})
    assert_match(/# Reminders.*\n1\. 2026-12-13\(Sun\) 07:00 Look up the weather.*\n2\. 2026-12-14\(Mon\) 07:30 weekdays/, out) # soonest first
    r = @db.pending_reminders.last
    assert_equal ["2026-12-13T07:00:00+09:00", nil, nil], r.values_at("due_at", "repeat", "requested_by")

    # Not from a heartbeat or a reminder job, but they may read the list.
    assert_includes @tools.call("edit_reminders", { "remove" => 1 }, { reminder: true }), "Error"
    assert_includes @tools.call("edit_reminders", { "add" => { "at" => "2026-12-20T07:00", "text" => "x" } }, { heartbeat: true }), "Error"
    assert_includes @tools.call("edit_heartbeat", { "add" => "x" }, { reminder: true }), "Error" # unavailable anyway
    assert_includes @tools.call("status", {}, { reminder: true, kind: "reminder" }), "2. "

    out = @tools.call("edit_reminders", { "remove" => "1" })
    assert_includes out, "Removed: 2026-12-13(Sun) 07:00 Look up the weather"
    assert_includes out, "The numbers have changed"
    refute_includes out, "trash" # no list
    assert_includes @tools.call("edit_reminders", { "remove" => 5 }), "Error: There is no reminder number 5"
    assert_includes @tools.call("edit_reminders", { "add" => { "at" => "2026-12-12T09:00", "text" => "x" } }), "has already passed"
    assert_includes @tools.call("edit_reminders", { "add" => "tomorrow" }), "Error"
    assert_equal 1, @db.pending_reminders.size
  end

  def test_one_off_fires_once_regardless_of_quiet_hours_and_conversation
    add("2026-12-12T10:30")
    @db.add_message(role: "user", content: "Hi") # mid-conversation, and @cfg is all quiet hours
    assert_empty heartbeat.remind(at("2026-12-12 10:29"))
    fired = heartbeat.remind(at("2026-12-12 10:31"))
    assert_equal 1, fired.size
    assert @worker.woken
    assert_empty heartbeat.remind(at("2026-12-12 10:32"))
    kind, payload = queued_payloads.first
    assert_equal "reminder", kind
    assert_equal ["Look up the weather and report it", "Emma", "2026-12-12T10:30:00+09:00", 1],
                 payload.values_at("text", "requested_by", "due_at", "late_minutes")
    assert_empty @db.pending_reminders
  end

  def test_one_off_long_missed_still_fires_once_and_says_so
    add("2026-12-12T10:30")
    fired = heartbeat.remind(at("2026-12-13 12:00"))
    assert_equal [1530], fired.map { _1["late_minutes"] }
    assert_empty @reminders.list
  end

  def test_repeating_moves_on_without_catching_up
    add("2026-12-12T10:30", repeat: "daily")
    assert_equal 1, heartbeat.remind(at("2026-12-12 10:30")).size
    assert_equal "2026-12-13T10:30:00+09:00", @reminders.list.first["due_at"]
    # Down for three days, back 20 minutes after a time: runs once, for the latest.
    fired = heartbeat.remind(at("2026-12-16 10:50"))
    assert_equal [["2026-12-16T10:30:00+09:00", 20]], fired.map { _1.values_at("due_at", "late_minutes") }
    assert_equal "2026-12-17T10:30:00+09:00", @reminders.list.first["due_at"]
    # Back long after the latest time: skipped, just moved on.
    assert_empty heartbeat.remind(at("2026-12-17 13:00"))
    assert_equal "2026-12-18T10:30:00+09:00", @reminders.list.first["due_at"]
    assert_equal 2, queued_payloads.size
  end

  def test_reminder_job_always_speaks
    add("2026-12-12T10:30")
    heartbeat.remind(at("2026-12-12 10:30"))
    tools = Mio::Tools.new(db: @db, reminders: @reminders)
    ollama = FakeOllama.new(tool_call("read_history", {}), answer("HEARTBEAT_OK It's sunny"), answer("Sunny today!"))
    agent = Mio::Agent.new(db: @db, ollama: ollama, tools: tools, persona: persona, config: @cfg)
    worker = Mio::Worker.new(db: @db, agent_factory: ->(_) { agent }, hub: Mio::Hub.new, persona: persona, logger: Logger.new(File::NULL))
    worker.send(:run, @db.claim_job)

    prompt = ollama.requests.first[:messages].last["content"]
    assert_includes prompt, "reminder"
    assert_includes prompt, "It is now the time (2026-12-12(Sat) 10:30) that Emma asked for"
    assert_includes prompt, "# To do\nLook up the weather and report it"
    refute_includes prompt, "past the scheduled time"
    assert_equal ["assistant", "chat", nil, "Sunny today!"], @db.messages.last.values_at("role", "kind", "reply_to", "content")
    assert_equal 1, @db.messages.size # the prompt is not stored
  end

  def test_late_reminder_prompt
    add("2026-12-12T10:30")
    heartbeat.remind(at("2026-12-13 12:00"))
    ollama = FakeOllama.new(answer("It is late"), answer("Sorry I'm late"))
    Mio::Agent.new(db: @db, ollama: ollama, tools: @tools, persona: persona, config: @cfg).run(@db.claim_job)
    assert_includes ollama.requests.first[:messages].last["content"], "it is now 1d 1h 30m past the scheduled time"
  end

  def test_failed_reminder_still_shows_what_it_was
    add("2026-12-12T10:30")
    heartbeat.remind(at("2026-12-12 10:30"))
    agent = Mio::Agent.new(db: @db, ollama: FakeOllama.new, tools: @tools, persona: persona, config: @cfg)
    worker = Mio::Worker.new(db: @db, agent_factory: ->(_) { agent }, hub: Mio::Hub.new, persona: persona, logger: Logger.new(File::NULL))
    worker.send(:run, @db.claim_job)
    assert_equal ["error", nil, "Sorry! (reminder: Look up the weather and report it)"], @db.messages.last.values_at("kind", "reply_to", "content")
  end

  def test_model_registers_a_reminder
    msg = @db.add_message(role: "user", content: "Tell me the weather at 7 tomorrow", speaker: "a@b", speaker_name: "Emma")
    @db.enqueue(msg["id"])
    ollama = FakeOllama.new(tool_call("edit_reminders", { "add" => { "at" => "2099-01-01T07:00:00+09:00", "text" => "Look up the weather and report it" } }),
                            answer("Registered"), answer("Got it memorized"))
    Mio::Agent.new(db: @db, ollama: ollama, tools: Mio::Tools.new(db: @db, reminders: Mio::Reminders.new(db: @db)),
                   persona: persona, config: @cfg).run(@db.claim_job)
    assert_equal [["Look up the weather and report it", "Emma"]], @db.pending_reminders.map { _1.values_at("text", "requested_by") }
  end

  def test_adds_payload_to_an_existing_database
    Dir.mktmpdir do |dir|
      path = File.join(dir, "old.sqlite3")
      raw = SQLite3::Database.new(path)
      raw.execute("CREATE TABLE jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, message_id INTEGER NOT NULL, kind TEXT NOT NULL DEFAULT 'chat', " \
                  "status TEXT NOT NULL, state TEXT, error TEXT, created_at TEXT NOT NULL, started_at TEXT, finished_at TEXT)")
      raw.close
      db = Mio::DB.new(path)
      db.enqueue(0, kind: "reminder", payload: { "text" => "x" })
      assert_equal({ "text" => "x" }, db.claim_job["payload"])
    end
  end

  def test_duration
    assert_equal "0m", Mio::Agent.duration(0)
    assert_equal "59m", Mio::Agent.duration(59)
    assert_equal "2h", Mio::Agent.duration(120)
    assert_equal "1d 1h 30m", Mio::Agent.duration(1530)
  end
end
