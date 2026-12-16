require_relative "test_helper"

class FlowTest < Minitest::Test
  include TestHelpers

  F = Mio::Flow

  def test_what_is_forbidden_after_what
    assert_nil F.denial([], %i[internal_read external_query], llm: :internal) # done together: checked against the history only
    assert_match "external_query cannot be done after internal_read", F.denial(%i[internal_read], %i[external_query], llm: :internal)
    assert_match "external_write cannot be done after internal_read", F.denial(%i[internal_read], %i[external_write], llm: :internal)
    assert_nil F.denial(%i[external_query], %i[internal_read], llm: :internal) # the other way round is fine
    assert_nil F.denial(%i[internal_read], %i[meta_write internal_write external_fetch], llm: :internal)
    %i[external_fetch external_query].each do |done|
      assert_match "meta_write cannot be done after #{done}", F.denial([done], %i[meta_write], llm: :internal)
      assert_match "external_write", F.denial([done], %i[external_write], llm: :internal)
      assert_nil F.denial([done], %i[internal_write], llm: :internal)
    end
    # What was turned forbids nothing.
    assert_nil F.denial(%i[declassified_read endorsed_fetch endorsed_query], %i[external_query external_write meta_write], llm: :internal)
  end

  def test_what_an_external_llm_may_be_given
    assert_match "only be given to an internal LLM", F.denial([], %i[internal_read], llm: :external)
    assert_nil F.denial([], %i[declassified_read external_query meta_write], llm: :external)
  end

  def test_the_history_and_turning
    assert_equal %i[internal_read external_fetch], F.after(%i[internal_read], %i[external_fetch internal_read])
    assert_equal :declassified_read, F.declassify(:internal_read)
    assert_equal :endorsed_fetch, F.endorse(:external_fetch)
    assert_equal :endorsed_query, F.endorse(:external_query)
    assert_equal :internal_write, F.endorse(:internal_write)
    assert_raises(ArgumentError) { F.denial([], %i[read], llm: :internal) }
  end

  def test_every_built_in_tool_says_what_it_does
    Mio::Tool.all.each { |t| assert_kind_of Array, t.ops_for({}), t.name }
    assert_equal %i[internal_read], Mio::Tool.find("search_history").ops_for({})
    assert_equal %i[meta_write], Mio::Tool.find("save_mindset").ops_for({})
    assert_equal %i[external_fetch], Mio::Tool.find("web_fetch").ops_for({})
  end

  def test_an_http_toolset_does_what_its_file_says
    assert_equal %i[external_query], TAVILY.toolset.ops
    assert_equal %i[external_query], Mio::HTTPToolset.ops_of({}, "") # saying nothing
    assert_equal %i[internal_read external_fetch], Mio::HTTPToolset.ops_of({ "ops" => %w[internal_read external_fetch] }, "") # a mailbox
    { %w[internal_read] => "written outside", %w[endorsed_query] => "cannot be given", %w[read] => "cannot be given",
      "external_query" => "a list" }.each do |ops, why|
      e = assert_raises(Mio::HTTPToolset::Error) { Mio::HTTPToolset.ops_of({ "ops" => ops }, "") }
      assert_includes e.message, why
    end
  end

  # --- a task's job ---

  def setup = @db = Mio::DB.new(":memory:")

  def run_as(mindset, *responses)
    @db.add_task(scope: "internal", proposed: {}, content: { "question" => "q", "urls" => [] }, status: "cleansed")
    id = @db.tasks(limit: 1).first["id"]
    @db.queue_task(id, input: Mio::Prompts.task_input({ "question" => "q" }))
    llm = FakeLLM.new(*responses)
    outside_worker(db: @db, llm: llm, mindsets: StoreOf.new([mindset])).run(@db.claim_job)
    [llm, id]
  end

  def results(llm) = llm.requests.drop(1).map { _1[:messages].last["content"] }

  def test_a_tasks_history_grows_with_what_its_calls_do
    records = Mio::Mindsets::Mindset.new(name: "records", description: "Reads the records", toolsets: [Mio::Mindsets::RECORDS])
    llm, id = run_as(records, tool_call("status", {}), tool_call("read_mindsets", {}), answer("Done"))
    refute_match "not authorized", results(llm).first
    assert_equal %i[internal_read], @db.task_history(id)
    assert_equal ["internal_read"], @db.task(id)["history"]
  end

  def test_a_call_not_authorized_is_not_run
    # On an endpoint not marked data: private, the user's data may not come in.
    records = Mio::Mindsets::Mindset.new(name: "records", description: "Reads the records", toolsets: [Mio::Mindsets::RECORDS], llm: "cloud")
    llm, id = run_as(records, tool_call("status", {}), answer("Done"))
    assert_match "Error: not authorized: internal_read cannot be done here", results(llm).first
    assert_empty @db.task_history(id)
  end

  # The user's data and the Web in one Mindset: it searches first, then
  # reads the records; once it has, it may not search again.
  def test_a_task_that_read_the_users_data_does_not_query_outside
    both = Mio::Mindsets::Mindset.new(name: "both", description: "Reads and searches", toolsets: [Mio::Mindsets::RECORDS, TAVILY.toolset])
    llm, id = run_as(both, tool_call("web_search", { "query" => "a" }), tool_call("status", {}),
                     tool_call("web_search", { "query" => "b" }), answer("Done"))
    first, second, third = results(llm)
    refute_match "not authorized", first
    refute_match "not authorized", second
    assert_equal "Error: not authorized: external_query cannot be done after internal_read, which this task has done.", third
    assert_equal %i[external_query internal_read], @db.task_history(id)
  end

  def test_an_older_db_gets_the_history_column
    Dir.mktmpdir do |dir|
      path = File.join(dir, "old.sqlite3")
      db = SQLite3::Database.new(path)
      db.execute("CREATE TABLE tasks (id INTEGER PRIMARY KEY AUTOINCREMENT, scope TEXT NOT NULL, proposed TEXT NOT NULL, content TEXT, " \
                 "requested_by TEXT, origin_job_id INTEGER, reply_to INTEGER, url_sources TEXT, status TEXT NOT NULL, " \
                 "blocked_reason TEXT, document TEXT, mindset TEXT, error TEXT, created_at TEXT NOT NULL, finished_at TEXT)")
      db.close
      mio = Mio::DB.new(path)
      task = mio.add_task(scope: "internal", proposed: {})
      mio.set_task_history(task["id"], %i[external_fetch])
      assert_equal %i[external_fetch], mio.task_history(task["id"])
    end
  end
end
