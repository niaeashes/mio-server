require_relative "test_helper"
require "rack/mock"

class DocumentsTest < Minitest::Test
  include TestHelpers

  def setup
    @root = Dir.mktmpdir
    @dir = File.join(@root, "documents")
    @documents = Mio::Documents.new(@dir)
  end

  def teardown = FileUtils.rm_rf(@root)

  def unchecked = File.join(@dir, "unchecked")

  def app = signed_in_app(db: Mio::DB.new(":memory:"), hub: Mio::Hub.new, worker: nil, persona: persona, documents: @documents)

  def get(path)
    status, _, body = app.call(Rack::MockRequest.env_for(path))
    [status, (JSON.parse(body.join) rescue nil)]
  end

  def write(task_id, time: Time.new(2026, 12, 13, 16, 20, 0, "+09:00"), markdown: "# Weather\n## Conclusion\nSunny.\n## Findings\n- 12 degrees")
    @documents.write(task_id: task_id, question: "Weather in Tokyo", markdown: markdown, sources: ["https://w.example/"], time: time)
  end

  def test_write_and_read
    name = write(12)
    assert_equal "2026-12-13-0012.md", name
    assert File.file?(File.join(unchecked, name)) # results come from outside: unchecked
    assert_empty Dir.children(unchecked).grep(/tmp/) # no leftovers
    assert_equal "unchecked", @documents.locate(name)
    doc = @documents.read("unchecked", name)
    assert_equal ["Weather", "unchecked"], doc.values_at("title", "state")
    assert_equal [12, "research", "Weather in Tokyo", ["https://w.example/"], "2026-12-13T16:20:00+09:00"],
                 doc["meta"].values_at("task", "origin", "question", "sources", "created_at")
    assert doc["body"].start_with?("# Weather\n")
    refute_includes doc["body"], "---"
    assert_equal "Sunny.", Mio::Documents.conclusion_of(doc["body"])
    assert_nil @documents.read("checked", name)
    assert_nil @documents.read("elsewhere", name)
  end

  def test_states_and_moves
    name = write(1)
    assert @documents.move(name, "quarantine")
    assert_equal "quarantine", @documents.locate(name)
    assert_equal ["quarantine"], @documents.list.map { _1["state"] }
    assert @documents.move(name, "checked")
    assert_equal "checked", @documents.locate(name)
    refute @documents.move("none.md", "checked")
    assert_raises(ArgumentError) { @documents.move(name, "trash") }
    # Put there by hand: the state of the place.
    FileUtils.mkdir_p(File.join(@dir, "quarantine"))
    File.write(File.join(@dir, "quarantine", "memo.md"), "# Quarantined by hand")
    by = @documents.list.to_h { [_1["name"], _1["state"]] }
    assert_equal({ name => "checked", "memo.md" => "quarantine" }, by)
    # Files right under the directory belong to no state.
    File.write(File.join(@dir, "loose.md"), "# Not anywhere")
    refute_includes @documents.list.map { _1["name"] }, "loose.md"
  end

  def test_conclusion_without_the_section
    assert_equal "Sunny.", Mio::Documents.conclusion_of("# Weather\n\nSunny.\n\n## Sources\n- https://x/")
    assert_equal "Sunny.\n- 12 degrees", Mio::Documents.conclusion_of("# Weather\n## Findings\nSunny.\n- 12 degrees")
    assert_equal 600, Mio::Documents.conclusion_of("## Conclusion\n#{"a" * 1000}").length
    # Notes from before the English headings (Japanese) use 結論.
    assert_equal "晴れ。", Mio::Documents.conclusion_of("# 天気\n## 結論\n晴れ。\n## わかったこと\n- 12度")
  end

  def test_hand_edits_and_hand_made_files
    name = write(1)
    path = File.join(unchecked, name)
    File.write(path, File.read(path).sub("Sunny.", "Rain."))
    assert_equal "Rain.", Mio::Documents.conclusion_of(@documents.read("unchecked", name)["body"]) # read afresh
    File.write(File.join(unchecked, "memo.md"), "# A note written by hand\nBody")
    File.write(File.join(unchecked, "no-heading.md"), "No heading")
    File.write(File.join(unchecked, "broken.md"), "---\n: [\n---\n# Broken front matter\n")
    File.write(File.join(unchecked, "café.md"), "# A non-ASCII name")
    File.write(File.join(unchecked, ".hidden.md"), "# Hidden")
    File.write(File.join(unchecked, "notes.txt"), "not md")
    File.write(File.join(unchecked, "old.md"), "---\ncard: 7\n---\n# An earlier research note")
    list = @documents.list
    assert_equal ["2026-12-13-0001.md", "broken.md", "café.md", "memo.md", "no-heading.md", "old.md"], list.map { _1["name"] }.sort
    by = list.to_h { [_1["name"], _1] }
    assert_equal "A note written by hand", by["memo.md"]["title"]
    assert_equal "no-heading", by["no-heading.md"]["title"]
    assert_equal "Broken front matter", by["broken.md"]["title"]
    assert_equal [true, true, false], by.values_at("memo.md", "2026-12-13-0001.md", "café.md").map { _1["openable"] }
    assert_nil by["memo.md"]["task"]
    assert_equal 7, by["old.md"]["task"] # notes from before documents
    assert by["memo.md"]["updated_at"]
    assert_equal "Body", @documents.read("unchecked", "memo.md")["body"].lines.last
  end

  def test_list_is_latest_first
    a = write(1, time: Time.new(2026, 12, 1, 9, 0, 0, "+09:00"))
    b = write(2, time: Time.new(2026, 12, 10, 9, 0, 0, "+09:00"))
    File.utime(Time.now - 60, Time.now - 60, File.join(unchecked, a))
    assert_equal [b, a], @documents.list.map { _1["name"] }
    File.utime(Time.now + 60, Time.now + 60, File.join(unchecked, a)) # edited: comes first
    assert_equal [a, b], @documents.list.map { _1["name"] }
    assert_equal [], Mio::Documents.new(File.join(@root, "none")).list
  end

  def test_migrates_old_research_notes_once
    old = File.join(@root, "reports")
    FileUtils.mkdir_p(old)
    File.write(File.join(old, "2026-12-01-0001.md"), "---\ncard: 1\n---\n# An earlier note")
    File.write(File.join(old, "memo.md"), "# Written by hand")
    io = StringIO.new
    assert_equal ["2026-12-01-0001.md", "memo.md"], @documents.migrate(old, logger: Logger.new(io))
    assert_includes io.string, "moved 2 research notes"
    refute File.exist?(old)
    assert_equal ["unchecked"], @documents.list.map { _1["state"] }.uniq
    assert_equal [], @documents.migrate(old) # once: nothing left to move

    # A name already taken is left where it is, and the directory kept.
    FileUtils.mkdir_p(old)
    File.write(File.join(old, "memo.md"), "# Another")
    io = StringIO.new
    assert_equal [], @documents.migrate(old, logger: Logger.new(io))
    assert_includes io.string, "not moved"
    assert_equal "# Written by hand", File.read(File.join(unchecked, "memo.md"))
  end

  def test_api
    name = write(3)
    status, body = get("/api/documents")
    assert_equal 200, status
    assert_equal [[name, "unchecked", "Weather in Tokyo"]], body["documents"].map { _1.values_at("name", "state", "question") }
    status, body = get("/api/documents/unchecked/#{name}")
    assert_equal 200, status
    assert_equal ["Weather", "unchecked"], body["document"].values_at("title", "state")
    assert_equal 404, get("/api/documents/checked/#{name}")[0]
    assert_equal 404, get("/api/documents/unchecked/2099-01-01-0001.md")[0]
    assert_equal 404, get("/api/reports")[0] # the old API is gone
  end

  def test_api_stays_in_the_directory
    File.write(File.join(@root, "secret.md"), "# Secret")
    FileUtils.mkdir_p(unchecked)
    File.write(File.join(@dir, "top.md"), "# Secret top")
    File.write(File.join(unchecked, ".hidden.md"), "# Hidden")
    File.symlink(File.join(@root, "secret.md"), File.join(unchecked, "link.md"))
    ["/api/documents/unchecked/..%2Fsecret.md", "/api/documents/unchecked/%2E%2E%2F..%2Fsecret.md", "/api/documents/unchecked/.hidden.md",
     "/api/documents/unchecked/link.md", "/api/documents/unchecked/..", "/api/documents/unchecked/secret",
     "/api/documents/unchecked/%FF.md", "/api/documents/unchecked/a%00.md", "/api/documents/../secret.md",
     "/api/documents/..%2F..%2Fsecret.md", "/api/documents/secret.md", "/api/documents/x/../../secret.md",
     "/api/documents/top.md", "/api/documents/documents/top.md"].each do |path|
      status, body = get(path)
      assert_equal 404, status, path
      refute_includes body.to_s, "Secret", path
    end
    refute_includes @documents.list.map { _1["name"] }, "link.md"
    assert_nil @documents.read("..", "secret.md")
    assert_nil @documents.locate("../secret.md")
  end
end
