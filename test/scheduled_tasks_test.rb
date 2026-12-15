require_relative "test_helper"

class ScheduledTasksTest < Minitest::Test
  include TestHelpers

  class FakeWorker
    attr_reader :woken

    def wake = @woken = true
    def publish_status; end
  end

  def setup
    @db = Mio::DB.new(":memory:")
    @now = at("2026-12-12 10:00") # Saturday
    @desk = Mio::TaskDesk.new(db: @db, clock: -> { @now })
    @tools = Mio::Tools.new(db: @db, task_desk: @desk)
    @cfg = Mio::Config.new(config_values(heartbeat: { interval: 0, quiet: "00:00-23:59", path: "/nonexistent" }))
    @worker = FakeWorker.new
  end

  def at(s) = Time.new(*s.split(/[- :]/).map(&:to_i), 0, "+09:00")

  def heartbeat = Mio::Heartbeat.new(db: @db, worker: @worker, config: @cfg, router: Mio::Router.new(llm: nil, db: @db))

  def task(n = 1) = @db.task(n)

  def add(at, text = "Look up the weather and report it", repeat: nil, by: "Emma")
    @desk.schedule(at: at, text: text, repeat: repeat, requested_by: by, origin: "chat")
  end

  def todo(args, context = {}) = @tools.call("create_task", { "kind" => "todo" }.merge(args), context)

  def run_job(ollama, job = @db.claim_job)
    agent = Mio::Agent.new(db: @db, ollama: ollama, tools: @tools, persona: persona, config: @cfg)
    Mio::Worker.new(db: @db, agent_factory: ->(_) { agent }, hub: Mio::Hub.new, persona: persona, logger: Logger.new(File::NULL))
               .send(:run, job)
  end

  def queued_payloads
    jobs = []
    while (job = @db.claim_job)
      jobs << job
    end
    jobs.map { [_1["mindset"], _1["payload"]] }
  end

  def test_parse_time
    assert_equal at("2026-12-13 07:00"), Mio::Tasks.parse_time("2026-12-13T07:00:00+09:00")
    assert_equal at("2026-12-13 07:00"), Mio::Tasks.parse_time("2026-12-13T07:00") # local, no seconds
    assert_equal at("2026-12-13 07:00"), Mio::Tasks.parse_time("2026-12-12T22:00:00Z")
    assert_equal at("2026-12-13 07:00"), Mio::Tasks.parse_time("2026-12-13 07:00:00.000+0900")
    assert_raises(ArgumentError) { Mio::Tasks.parse_time("tomorrow morning") }
    assert_raises(ArgumentError) { Mio::Tasks.parse_time("2026-13-40T07:00") }
  end

  def test_next_due
    sat = at("2026-12-12 07:00")
    assert_equal at("2026-12-13 07:00"), Mio::Tasks.next_due(sat, "daily")
    assert_equal at("2026-12-19 07:00"), Mio::Tasks.next_due(sat, "weekly")
    assert_equal at("2026-12-14 07:00"), Mio::Tasks.next_due(sat, "weekdays")
    assert_equal at("2026-12-14 07:00"), Mio::Tasks.first_due(sat, "weekdays")
    assert_equal at("2026-12-15 07:00"), Mio::Tasks.next_due(at("2026-12-14 07:00"), "weekdays")
    assert_equal at("2027-01-01 07:00"), Mio::Tasks.next_due(at("2026-12-31 07:00"), "daily")
  end

  def test_schedule_validates
    assert_raises(ArgumentError) { add("2026-12-12T09:59:00+09:00") } # past
    assert_raises(ArgumentError) { add("2026-12-13T07:00", "") }
    assert_raises(ArgumentError) { add("2026-12-13T07:00", "a" * 201) }
    assert_raises(ArgumentError) { add("2026-12-13T07:00", repeat: "0 7 * * *") }
    20.times { add("2026-12-13T07:00") }
    e = assert_raises(ArgumentError) { add("2026-12-13T07:00") }
    assert_includes e.message, "at most 20"
  end

  def test_a_todo_task_is_scheduled_as_it_was_asked
    t = add("2026-12-13T07:00", repeat: "daily")
    assert_equal ["internal", "todo", "scheduled", "2026-12-13T07:00:00+09:00", "daily", "tell", "Emma", "chat"],
                 t.values_at("scope", "kind", "status", "due_at", "repeat", "tell", "requested_by", "origin")
    # Asked and worked on are the same: it stays inside.
    assert_equal({ "text" => "Look up the weather and report it" }, t["content"])
    assert_equal t["content"], t["proposed"]
    assert_nil t["mindset"] # chosen when its time comes
  end

  def test_create_and_cancel_with_the_tools
    out = todo({ "at" => "2026-12-14T07:30:00+09:00", "text" => "Say it is time to take out the trash", "repeat" => "weekdays" },
               { speaker: "Emma" })
    assert_equal "Scheduled: #1 2026-12-14(Mon) 07:30 weekdays Say it is time to take out the trash (requested by Emma)", out
    todo({ "at" => "2026-12-13T07:00", "text" => "Look up the weather and report it" })
    out = @tools.call("status", {})
    assert_match(/# Scheduled tasks.*\n- #2 2026-12-13\(Sun\) 07:00 Look up the weather.*\n- #1 2026-12-14\(Mon\) 07:30 weekdays/, out) # soonest first

    # Fields of the other kind are refused, not dropped.
    assert_includes todo({ "at" => "2026-12-13T07:00", "text" => "x", "question" => "q" }), "question is for research"
    assert_includes @tools.call("create_task", { "question" => "q", "at" => "2026-12-13T07:00" }), "at is for todo"
    assert_includes todo({ "at" => "2026-12-12T09:00", "text" => "x" }), "has already passed"
    assert_includes todo({ "text" => "x" }), "Error: at must be"
    assert_includes @tools.call("create_task", { "kind" => "mail" }), "must be research or todo"

    # Not from a heartbeat, an assistant job or a report, but they may read the list.
    [{ message_id: 0 }, { message_id: 0 }].each do |ctx|
      assert_includes todo({ "at" => "2026-12-20T07:00", "text" => "x" }, ctx), "only when replying to the user"
      assert_includes @tools.call("cancel_task", { "id" => 1 }, ctx), "only when replying to the user"
      assert_includes @tools.call("status", {}, ctx), "- #1 "
    end
    assert_includes @tools.call("cancel_task", { "id" => 1 }, { message_id: 0, tainted: true }), "cannot be used now"

    out = @tools.call("cancel_task", { "id" => "2" })
    assert_equal "Cancelled: #2 2026-12-13(Sun) 07:00 Look up the weather and report it", out
    assert_includes @tools.call("cancel_task", { "id" => 2 }), "There is no scheduled task #2"
    assert_includes @tools.call("cancel_task", { "id" => 99 }), "There is no scheduled task #99"
    assert_equal [1], @desk.scheduled.map { _1["id"] }
    # A cancelled task never runs.
    assert_equal "cancelled", task(2)["status"]
    assert task(2)["finished_at"]
    assert_empty heartbeat.dispatch(at("2026-12-13 08:00"))
  end

  def test_one_off_fires_once_regardless_of_quiet_hours_and_conversation
    add("2026-12-12T10:30")
    @db.add_message(role: "user", content: "Hi") # mid-conversation, and @cfg is all quiet hours
    assert_empty heartbeat.dispatch(at("2026-12-12 10:29"))
    fired = heartbeat.dispatch(at("2026-12-12 10:31"))
    assert_equal 1, fired.size
    assert @worker.woken
    assert_empty heartbeat.dispatch(at("2026-12-12 10:32"))
    kind, payload = queued_payloads.first
    assert_equal "assistant", kind # the Mindset the Router chose
    assert_equal({ "task_id" => 1, "due_at" => "2026-12-12T10:30:00+09:00", "late_minutes" => 1 }, payload)
    assert_empty @desk.scheduled
    # The Router chose the Mindset; the task waits for its job.
    assert_equal ["queued", "assistant"], task.values_at("status", "mindset")
  end

  def test_one_off_long_missed_still_fires_once_and_says_so
    add("2026-12-12T10:30")
    fired = heartbeat.dispatch(at("2026-12-13 12:00"))
    assert_equal [1530], fired.map { _1["late_minutes"] }
    assert_empty @desk.scheduled
  end

  def test_repeating_moves_on_without_catching_up
    add("2026-12-12T10:30", repeat: "daily")
    assert_equal 1, heartbeat.dispatch(at("2026-12-12 10:30")).size
    assert_equal "2026-12-13T10:30:00+09:00", @desk.scheduled.first["due_at"]
    # It stays scheduled, with the Mindset it runs with.
    assert_equal ["scheduled", "assistant"], task.values_at("status", "mindset")
    # Down for three days, back 20 minutes after a time: runs once, for the latest.
    fired = heartbeat.dispatch(at("2026-12-16 10:50"))
    assert_equal [["2026-12-16T10:30:00+09:00", 20]], fired.map { _1.values_at("due_at", "late_minutes") }
    assert_equal "2026-12-17T10:30:00+09:00", @desk.scheduled.first["due_at"]
    # Back long after the latest time: skipped, just moved on.
    assert_empty heartbeat.dispatch(at("2026-12-17 13:00"))
    assert_equal "2026-12-18T10:30:00+09:00", @desk.scheduled.first["due_at"]
    assert_equal 2, queued_payloads.size
  end

  def test_task_job_always_speaks_and_ends_a_one_off_task
    add("2026-12-12T10:30")
    heartbeat.dispatch(at("2026-12-12 10:30"))
    ollama = FakeOllama.new(tool_call("read_history", {}), answer("Sunny today!"))
    run_job(ollama)

    prompt = ollama.requests.first[:messages].last["content"]
    assert_includes prompt, "This is a reminder"
    assert_includes prompt, "It is now the time (2026-12-12(Sat) 10:30) that Emma asked for"
    assert_includes prompt, "# To do\nLook up the weather and report it"
    refute_includes prompt, "past the scheduled time"
    assert_equal ["assistant", "chat", nil, "Sunny today!"], @db.messages.last.values_at("role", "kind", "reply_to", "content")
    # A task told always: its job's input asks it not to stay silent.
    refute_includes prompt, Mio::Prompts::NOTHING_TO_SAY
    assert_equal 1, @db.messages.size # the prompt is not stored
    assert_equal "done", task["status"]
    assert task["finished_at"]
  end

  def test_a_repeating_task_stays_scheduled_through_its_runs
    add("2026-12-12T10:30", repeat: "daily")
    heartbeat.dispatch(at("2026-12-12 10:30"))
    run_job(FakeOllama.new(answer("x")))
    assert_equal ["scheduled", nil], task.values_at("status", "finished_at")
  end

  def test_a_task_whose_time_came_can_no_longer_be_cancelled
    add("2026-12-12T10:30")
    heartbeat.dispatch(at("2026-12-12 10:30"))
    assert_includes @tools.call("cancel_task", { "id" => 1 }), "There is no scheduled task #1"
    assert_equal "queued", task["status"]
  end

  def test_late_task_prompt
    add("2026-12-12T10:30")
    heartbeat.dispatch(at("2026-12-13 12:00"))
    ollama = FakeOllama.new(answer("Sorry I'm late"))
    Mio::Agent.new(db: @db, ollama: ollama, tools: @tools, persona: persona, config: @cfg).run(@db.claim_job)
    assert_includes ollama.requests.first[:messages].last["content"], "it is now 1d 1h 30m past the scheduled time"
  end

  def test_failed_task_still_shows_what_it_was
    add("2026-12-12T10:30")
    heartbeat.dispatch(at("2026-12-12 10:30"))
    run_job(FakeOllama.new)
    assert_equal ["error", nil, "Sorry! (reminder: Look up the weather and report it)"], @db.messages.last.values_at("kind", "reply_to", "content")
    assert_equal "failed", task["status"]
    assert task["error"]
  end

  def test_model_registers_a_todo_task
    msg = @db.add_message(role: "user", content: "Tell me the weather at 7 tomorrow", speaker: "a@b", speaker_name: "Emma")
    @db.enqueue(msg["id"])
    ollama = FakeOllama.new(tool_call("create_task", { "kind" => "todo", "at" => "2099-01-01T07:00:00+09:00", "text" => "Look up the weather and report it" }),
                            answer("Got it memorized"))
    Mio::Agent.new(db: @db, ollama: ollama, tools: @tools, persona: persona, config: @cfg).run(@db.claim_job)
    assert_equal [["Look up the weather and report it", "Emma", 1]],
                 @desk.scheduled.map { [Mio::Tasks.question(_1), _1["requested_by"], _1["origin_job_id"]] }
  end

  def test_reminders_of_an_existing_database_become_todo_tasks
    dir = Dir.mktmpdir
    path = File.join(dir, "old.sqlite3")
    raw = SQLite3::Database.new(path)
    raw.execute("CREATE TABLE jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, message_id INTEGER NOT NULL, kind TEXT NOT NULL DEFAULT 'chat', " \
                "status TEXT NOT NULL, state TEXT, payload TEXT, error TEXT, created_at TEXT NOT NULL, started_at TEXT, finished_at TEXT)")
    raw.execute("CREATE TABLE reminders (id INTEGER PRIMARY KEY AUTOINCREMENT, due_at TEXT NOT NULL, text TEXT NOT NULL, repeat TEXT, " \
                "requested_by TEXT, created_at TEXT NOT NULL, done_at TEXT)")
    raw.execute("INSERT INTO reminders (due_at, text, repeat, requested_by, created_at) VALUES " \
                "('2099-01-01T07:00:00+09:00', 'Trash day', 'weekly', 'Emma', 'x')")
    raw.execute("INSERT INTO reminders (due_at, text, created_at, done_at) VALUES ('2026-12-01T07:00:00+09:00', 'Umbrella', 'x', 'y')")
    # Fired but not run yet when the server stopped.
    payload = { "reminder_id" => 2, "text" => "Umbrella", "requested_by" => "Ken", "due_at" => "2026-12-01T07:00:00+09:00", "late_minutes" => 3 }
    raw.execute("INSERT INTO jobs (message_id, kind, status, payload, created_at) VALUES (0, 'reminder', 'queued', ?, '2026-12-01T07:03:00+09:00')", [JSON.generate(payload)])
    raw.execute("INSERT INTO jobs (message_id, kind, status, created_at) VALUES (0, 'heartbeat', 'done', 'x')")
    raw.close

    db = Mio::DB.new(path)
    assert_equal [["todo", "scheduled", "Trash day", "weekly", "Emma", "tell"], ["todo", "done", "Umbrella", nil, nil, "tell"]],
                 [db.task(1), db.task(2)].map { [_1["kind"], _1["status"], Mio::Tasks.question(_1), _1["repeat"], _1["requested_by"], _1["tell"]] }
    assert_equal [1], db.scheduled_tasks.map { _1["id"] }
    # The waiting job runs a task of its own; it gets its input when it runs (Worker#adopt).
    job = db.claim_job(outside: false)
    assert_equal ["assistant", nil, { "task_id" => 3, "due_at" => "2026-12-01T07:00:00+09:00", "late_minutes" => 3 }],
                 job.values_at("mindset", "input", "payload")
    assert_equal ["queued", "Umbrella", "Ken"], db.task(3).values_at("status", "content", "requested_by").then { [_1, _2["text"], _3] }
    ollama = FakeOllama.new(answer("Take an umbrella!"))
    agent = Mio::Agent.new(db: db, ollama: ollama, tools: Mio::Tools.new(db: db), persona: persona, config: @cfg)
    Mio::Worker.new(db: db, agent_factory: ->(_) { agent }, hub: Mio::Hub.new, persona: persona, logger: Logger.new(File::NULL)).send(:run, job)
    assert_nil db.job(job["id"])["error"]
    assert_includes ollama.requests.first[:messages].last["content"], "# To do\nUmbrella"
    assert_equal ["Take an umbrella!", "done"], [db.messages.last["content"], db.task(3)["status"]]
    # Once only; the old table is kept out of the way.
    db = Mio::DB.new(path)
    assert_nil db.task(4)
    raw = SQLite3::Database.new(path)
    assert_equal [["reminders_migrated"]], raw.execute("SELECT name FROM sqlite_master WHERE name LIKE 'reminders%'")
    raw.close
  ensure
    FileUtils.rm_rf(dir)
  end

  def test_duration
    assert_equal "0m", Mio::Agent.duration(0)
    assert_equal "59m", Mio::Agent.duration(59)
    assert_equal "2h", Mio::Agent.duration(120)
    assert_equal "1d 1h 30m", Mio::Agent.duration(1530)
  end
end
