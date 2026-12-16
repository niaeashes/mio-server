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
    # web_fetch: a URL the user gave is a fetch; any other, a query.
    fetch = Mio::Tool.find("web_fetch")
    given = { given: ["https://w.example/a"] }
    assert_equal %i[external_fetch], fetch.ops_for({ "url" => "https://W.example/a" }, given)
    assert_equal %i[external_query], fetch.ops_for({ "url" => "https://w.example/b" }, given)
    assert_equal %i[external_query], fetch.ops_for({})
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

  def run_as(mindset, *responses, urls: [], history: nil)
    @db.add_task(scope: "internal", proposed: {}, content: { "question" => "q", "urls" => urls }, status: "cleansed")
    id = @db.tasks(limit: 1).first["id"]
    @db.set_task_history(id, history) if history
    @db.queue_task(id, input: Mio::Prompts.task_input({ "question" => "q", "urls" => urls }))
    llm = FakeLLM.new(*responses)
    outside_worker(db: @db, llm: llm, mindsets: StoreOf.new([mindset])).run(@db.claim_job)
    [llm, id]
  end

  # What the chat gives a task is declassified when the fixed rules find
  # nothing private in it; else the task holds the user's data.
  def test_a_task_starts_from_what_the_chat_gave_it
    terms = Mio::Privacy::Rules.new(terms: ["Sakura Elementary"])
    desk = Mio::TaskDesk.new(db: @db, rules: terms)
    plain = desk.create({ "question" => "Weather in Tokyo on December 14, 2026", "urls" => [] })
    school = desk.create({ "question" => "Winter break at Sakura Elementary", "urls" => [] })
    phone = Mio::TaskDesk.new(db: @db).create({ "question" => "Who has the number 090-1234-5678", "urls" => [] })
    assert_equal [%i[declassified_read], %i[internal_read], %i[internal_read]], [plain, school, phone].map { @db.task_history(_1["id"]) }
  end

  # A task that holds the user's data does not run on an endpoint not
  # marked private: it fails before anything is sent.
  def test_a_task_holding_the_users_data_needs_an_internal_llm
    reader = Mio::Mindsets::Mindset.new(name: "reader", description: "Reads pages", toolsets: [Mio::Mindsets::FETCH], llm: "cloud")
    llm, id = run_as(reader, answer("Done"), history: %i[internal_read])
    assert_empty llm.requests
    assert_equal "failed", @db.task(id)["status"]
    assert_includes @db.task(id)["error"], "this task holds what internal_read brings"
    llm, id = run_as(reader, answer("Done"), history: %i[declassified_read])
    assert_equal [1, "done"], [llm.requests.size, @db.task(id)["status"]]
  end

  # The URL the user gave is fetched as it is; one that a page or a search
  # gave is chosen by the model, so it counts as a query.
  def test_where_a_url_came_from_decides_what_fetching_it_does
    reader = Mio::Mindsets::Mindset.new(name: "reader", description: "Reads pages", toolsets: [Mio::Mindsets::FETCH])
    _, id = run_as(reader, tool_call("web_fetch", { "url" => "https://w.example/tenki" }), answer("Done"),
                   urls: ["https://w.example/tenki"], history: %i[internal_read])
    assert_equal %i[internal_read external_fetch], @db.task_history(id)
    llm, id = run_as(reader, tool_call("web_fetch", { "url" => "https://other.example/" }), answer("Done"), history: %i[internal_read])
    assert_match "external_query cannot be done after internal_read", results(llm).first
    assert_equal %i[internal_read], @db.task_history(id)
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
