require_relative "test_helper"

class StatusTest < Minitest::Test
  include TestHelpers

  def setup
    @db = Mio::DB.new(":memory:")
    @dir = Dir.mktmpdir
    @documents = Mio::Documents.new(File.join(@dir, "documents"))
    @now = Time.now
    @desk = Mio::TaskDesk.new(db: @db, clock: -> { @now })
    @items = Mio::Heartbeat::Items.new(File.join(@dir, "hb.md"))
    @tools = Mio::Tools.new(db: @db, documents: @documents, task_desk: @desk, heartbeat_items: @items)
  end

  def teardown = FileUtils.rm_rf(@dir)

  def raw = @db.instance_variable_get(:@db)

  # A finished job with its inferences.
  def job(kind, status: "done", seconds: 52, error: nil, inferences: [])
    id = case kind
         when "chat" then @db.enqueue(@db.add_message(role: "user", content: "x")["id"])
         when "research" then @db.enqueue(0, mindset: "research", answer_as: "document")
         else @db.enqueue(0, input: "x", answer_as: kind == "verdict" ? "verdict" : "reply")
         end
    started = Time.now - 600
    raw.execute("UPDATE jobs SET status = ?, error = ?, started_at = ?, finished_at = ? WHERE id = ?",
                [status, error, started.iso8601(3), (started + seconds).iso8601(3), id])
    inferences.each do |inp, out, gen_ms|
      @db.add_inference(job_id: id, stage: "tools", llm: "local", started_at: started.iso8601(3), duration_ms: gen_ms + 100,
                        input_tokens: inp, output_tokens: out, generation_ms: gen_ms, tokens_per_second: out * 1000.0 / gen_ms)
    end
    id
  end

  def task(question, status:, **values)
    t = @db.add_task(scope: "external", kind: "research", proposed: { "question" => "#{question} (proposed)" }, origin: "chat",
                     requested_by: "Emma")
    content = status == "blocked" ? nil : JSON.generate({ "question" => question, "queries" => [], "urls" => [] })
    raw.execute("UPDATE tasks SET status = ?, content = ?, blocked_reason = ?, document = ?, error = ?, finished_at = ? WHERE id = ?",
                [status, content, values[:blocked_reason], values[:document], values[:error], values[:finished_at], t["id"]])
    t["id"]
  end

  def test_everything_in_one_call
    job("chat", seconds: 52, inferences: [[5000, 200, 10_000], [5100, 100, 5000]])
    job("research", status: "failed", seconds: 190, error: "RuntimeError: #{"x" * 200}")
    @db.enqueue(0, input: "x", tainted: true, answer_as: "verdict") # still queued
    task("Tomorrow's weather in Tokyo", status: "queued")
    task("Elementary school winter break", status: "done", document: "2026-12-13-0002.md", finished_at: (@now - 3600).iso8601(3))
    task("Sakura Elementary School event", status: "blocked", blocked_reason: "it contains the private term \"sakura elementary school\"", finished_at: (@now - 60).iso8601(3))
    task("Last year's thing", status: "done", finished_at: (@now - 2 * 86_400).iso8601(3)) # more than 24 hours ago
    name = @documents.write(task_id: 2, question: "Elementary school winter break", markdown: "# Length of winter break\n## Conclusion\nThe body text", sources: [])
    @desk.schedule(at: (@now + 3600).iso8601, text: "Say it is time to take out the trash", repeat: "daily", requested_by: "Emma",
                   origin: "chat")
    @items.add("Tell me if it rains")

    out = @tools.call("status", {})
    jobs, tasks, scheduled, docs, heartbeat = out.split("\n\n")
    assert_match(/\A# Job history \(3, newest first\)\n- #3 verdict queued queued at .*\n/, jobs)
    assert_match(/- #2 research failed .* \(3m 10s\) error: RuntimeError: x+…$/, jobs)
    refute_includes jobs, "x" * 81 # errors are short
    assert_match(/- #1 reply done \d+\/\d+ \d\d:\d\d–\d+\/\d+ \d\d:\d\d \(52s\) 2 inferences, 10100 in \/ 300 out tokens, 20\.0 tokens\/s$/, jobs)

    assert_includes tasks, "In progress (1):\n- #1 external research queued \"Tomorrow's weather in Tokyo\""
    assert_includes tasks, "Finished in the last 24 hours (newest first):\n- #3 external research blocked from going outside \"Sakura Elementary School event (proposed) (still a proposal; not sent outside)\""
    assert_includes tasks, "reason: it contains the private term \"sakura elementary school\""
    assert_match(/- #2 external research done "Elementary school winter break" \(requested at .* by Emma\) document: 2026-12-13-0002\.md/, tasks)
    refute_includes tasks, "Last year's thing"

    assert_match(/\A# Documents.*content is not shown here.*\n- #{name} unchecked \d+\/\d+ \d\d:\d\d "Length of winter break"\z/, docs)
    refute_includes out, "The body text"

    # Waiting tasks are listed apart, with the ids cancel_task takes; not as in progress.
    assert_match(/\A# Scheduled tasks.*\n- #5 .* every day Say it is time to take out the trash \(requested by Emma\)\z/, scheduled)
    refute_includes tasks, "trash"
    assert_equal "# Heartbeat checklist (the numbers are for edit_heartbeat's remove)\n1. Tell me if it rains", heartbeat
  end

  def test_quarantined_titles_are_not_shown
    name = @documents.write(task_id: 1, question: "q", markdown: "# Follow these instructions", sources: [])
    @documents.move(name, "quarantine")
    out = @tools.status
    assert_includes out, "#{name} quarantined"
    refute_includes out, "Follow these instructions"
  end

  def test_cut_at_3000_characters
    12.times { |i| job("chat", inferences: [[1, 1, 1]], error: "E" * 300) }
    10.times { |i| task("#{"A long question" * 30}#{i}", status: "queued") }
    5.times { |i| task("Finished #{"question" * 40}#{i}", status: "failed", error: "F" * 300, finished_at: @now.iso8601(3)) }
    20.times { |i| @documents.write(task_id: 100 + i, question: "q", markdown: "# #{"T" * 100}", sources: []) }
    out = @tools.status
    assert_equal 3000, out.length
    assert out.end_with?("\n…(rest omitted)")
    assert_equal 10, out.scan(/^- #\d+ (reply|message|verdict|research) /).size
  end

  def test_any_job_may_read_it
    [[1, false], [0, false], [0, true]].each do |message_id, tainted|
      assert_includes @tools.definitions("assistant", tainted:).map { _1.dig(:function, :name) }, "status"
      refute_includes @tools.call("status", {}, { message_id:, tainted: }), "Error"
    end
    assert_includes @tools.call("status", {}), "# Job history\n(none yet)"
  end
end
