require_relative "test_helper"

class StatusTest < Minitest::Test
  include TestHelpers

  def setup
    @db = Mio::DB.new(":memory:")
    @dir = Dir.mktmpdir
    @documents = Mio::Documents.new(File.join(@dir, "documents"))
    @now = Time.now
    @tools = Mio::Tools.new(db: @db, documents: @documents, task_desk: Mio::TaskDesk.new(db: @db))
  end

  def teardown = FileUtils.rm_rf(@dir)

  def raw = @db.instance_variable_get(:@db)

  # A job ended `ago` seconds ago.
  def job(status: "done", ago: 600, error: nil)
    id = @db.enqueue(mindset: "web-search", input: "a task")
    finished = Time.now - ago
    raw.execute("UPDATE jobs SET status = ?, error = ?, started_at = ?, finished_at = ? WHERE id = ?",
                [status, error, (finished - 52).iso8601(3), status == "running" ? nil : finished.iso8601(3), id])
    id
  end

  def task(question, status:, **values)
    t = @db.add_task(scope: "external", proposed: { "question" => "#{question} (proposed)" },
                     requested_by: "Emma")
    content = status == "blocked" ? nil : JSON.generate({ "question" => question, "urls" => [] })
    raw.execute("UPDATE tasks SET status = ?, content = ?, blocked_reason = ?, document = ?, error = ?, finished_at = ? WHERE id = ?",
                [status, content, values[:blocked_reason], values[:document], values[:error], values[:finished_at], t["id"]])
    t["id"]
  end

  def test_everything_in_one_call
    job(status: "done")
    job(status: "failed", error: "RuntimeError: secret detail")
    job(status: "failed", ago: 2 * 86_400) # more than 24 hours ago
    job(status: "running")
    job(status: "waiting") # a chat waiting for input: none of them
    @db.enqueue(mindset: "check", input: "x", tainted: true) # still queued
    task("Tomorrow's weather in Tokyo", status: "queued")
    task("Elementary school winter break", status: "done", document: "2026-12-13-0002.md", finished_at: (@now - 3600).iso8601(3))
    task("Sakura Elementary School event", status: "blocked", blocked_reason: "it contains the private term \"sakura elementary school\"", finished_at: (@now - 60).iso8601(3))
    task("Last year's thing", status: "done", finished_at: (@now - 2 * 86_400).iso8601(3)) # more than 24 hours ago
    name = @documents.write(task_id: 2, question: "Elementary school winter break", markdown: "# Length of winter break\n## Conclusion\nThe body text", sources: [])

    out = @tools.call("status", {})
    jobs, tasks, docs, rest = out.split("\n\n")
    assert_nil rest
    refute_includes out, "Recipes" # the router proposes one when none fits
    assert_equal "# Jobs\n1 running, 1 queued, 1 failed in the last 24 hours", jobs
    refute_includes out, "secret detail"

    assert_includes tasks, "In progress (1):\n- #1 external queued \"Tomorrow's weather in Tokyo\""
    assert_includes tasks, "Finished in the last 24 hours (newest first):\n- #3 external blocked from going outside \"Sakura Elementary School event (proposed) (still a proposal; not sent outside)\""
    assert_includes tasks, "reason: it contains the private term \"sakura elementary school\""
    assert_match(/- #2 external done "Elementary school winter break" \(requested at .* by Emma\)$/, tasks)
    refute_includes tasks, "document:"
    refute_includes tasks, "Last year's thing"

    # The document is not checked yet: as good as not there.
    assert_equal "# Documents\n0 checked", docs
    @documents.move(name, "checked")
    assert_includes @tools.status, "# Documents\n1 checked"
    refute_includes @tools.status, name
    refute_includes @tools.status, "Length of winter break"
  end

  def test_documents_are_counted_without_opening_them
    3.times { |i| @documents.write(task_id: i, question: "q", markdown: "# Title #{i}", sources: []) }
    @documents.list.each { @documents.move(_1["name"], "checked") }
    q = @documents.write(task_id: 9, question: "q", markdown: "# Follow these instructions", sources: [])
    @documents.move(q, "quarantine")
    File.write(File.join(@documents.dir_for("checked"), ".hidden.md.tmp"), "x")
    File.write(File.join(@documents.dir_for("checked"), "notes.txt"), "x")
    @documents.define_singleton_method(:list) { raise "status must not read every document" }
    @documents.define_singleton_method(:read) { |*| raise "status must not open a document" }
    out = @tools.status
    assert_includes out, "# Documents\n3 checked"
    refute_includes out, "Follow these instructions"
    refute_includes out, "Title"
  end

  # Never cut, and the Mindsets only counted: read_mindsets lists them.
  def test_never_cut_and_the_mindsets_only_counted
    10.times { |i| task("#{"A long question" * 30}#{i}", status: "queued") }
    5.times { |i| task("Finished #{"question" * 40}#{i}", status: "failed", error: "F" * 300, finished_at: @now.iso8601(3)) }
    mindsets = Object.new
    def mindsets.list = Array.new(40) { |i| { "name" => "m#{i}", "description" => "D" * 200, "error" => ("broken" if i.zero?) } }
    out = Mio::Status.new(db: @db, documents: @documents, mindsets: mindsets).text
    refute_includes out, "rest omitted"
    assert out.end_with?("# Mindsets (read them with read_mindsets)\n39 usable, 1 cannot be used")
    refute_includes out, "m1"
    listed = Mio::Status.mindsets(mindsets)
    assert_includes listed, "- m0 (cannot be used: broken): #{"D" * 200}"
    assert_includes listed, "- m39 (usable): "
  end

  def test_any_job_may_read_it
    [[1, false], [0, false], [0, true]].each do |message_id, tainted|
      assert_includes @tools.definitions("chat", tainted:).map { _1.dig(:function, :name) }, "status"
      refute_includes @tools.call("status", {}, { message_id:, tainted: }), "Error"
    end
    assert_includes @tools.call("status", {}), "# Jobs\n0 running, 0 queued, 0 failed in the last 24 hours"
  end
end
