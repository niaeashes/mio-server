require_relative "test_helper"

class FlowTest < Minitest::Test
  include TestHelpers

  F = Mio::Flow

  def test_what_is_forbidden_in_what
    assert_nil F.denial(F::NOTHING, %i[internal_read external_query], llm: :internal) # done together: checked against the attribute before
    assert_match "external_query cannot be done in internal_read", F.denial(%i[internal_read], %i[external_query], llm: :internal)
    assert_match "external_write cannot be done in internal_read", F.denial(%i[internal_read], %i[external_write], llm: :internal)
    assert_nil F.denial(%i[external_query], %i[internal_read], llm: :internal) # the other way round is fine
    assert_nil F.denial(%i[internal_read], %i[meta_write internal_write external_fetch], llm: :internal)
    %i[external_fetch external_query].each do |state|
      assert_match "meta_write cannot be done in #{state}", F.denial([state], %i[meta_write], llm: :internal)
      assert_match "external_write", F.denial([state], %i[external_write], llm: :internal)
      assert_nil F.denial([state], %i[internal_write], llm: :internal)
    end
    # What was judged forbids nothing.
    assert_nil F.denial(%i[declassified_read endorsed_fetch endorsed_query], %i[external_query external_write meta_write], llm: :internal)
  end

  def test_what_an_external_llm_may_be_given
    assert_match "only be given to an internal LLM", F.denial(F::NOTHING, %i[internal_read], llm: :external)
    assert_nil F.denial(F::NOTHING, %i[external_query meta_write], llm: :external)
    assert_match "this task is in internal_read", F.llm_denial(%i[internal_read], llm: :external)
    assert_nil F.llm_denial(%i[internal_read], llm: :internal)
    assert_nil F.llm_denial(%i[declassified_read external_query], llm: :external)
  end

  def test_what_ops_move_on
    assert_equal %i[external_fetch internal_read], F.after(%i[internal_read], %i[external_fetch internal_read internal_write])
    assert_equal %i[declassified_read internal_read], F.after(%i[declassified_read], %i[internal_read]) # what is read now is not declassified
    assert_equal %i[endorsed_query external_query], F.after(%i[endorsed_query], %i[external_query])
    assert_raises(ArgumentError) { F.denial(F::NOTHING, %i[read], llm: :internal) }
    assert_raises(ArgumentError) { F.after(F::NOTHING, %i[endorsed_query]) } # a judgment's, not an operation
    assert_raises(ArgumentError) { F.state(%i[meta_write]) }
  end

  def test_declassify_turns_internal_read_to_declassified_read
    assert_equal %i[declassified_read external_query], F.declassify(%i[internal_read external_query])
    assert_equal F::NOTHING, F.declassify(F::NOTHING)
  end

  def test_endorse_turns_external_to_endorsed
    assert_equal %i[endorsed_fetch endorsed_query internal_read], F.endorse(%i[external_fetch external_query internal_read])
    assert_nil F.denial(F.endorse(%i[external_query]), %i[meta_write], llm: :internal)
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

  def run_as(mindset, *responses, urls: [], attribute: F::NOTHING)
    content = { "question" => "q", "urls" => urls }
    id = @db.add_task(content: content, attribute: attribute)["id"]
    llm = FakeLLM.new(*responses)
    outside_worker(db: @db, llm: llm, mindsets: StoreOf.new([mindset])).run(@db.jobs.claim)
    [llm, id]
  end

  def changes(id) = @db.audit(kind: "attribute_changed").select { _1["task_id"] == id }

  # What the chat gives a task was read from the user's data; Declassify's
  # judgment turns it to declassified_read when it lets it cross.
  def test_a_task_starts_from_what_the_chat_gave_it
    privacy = Mio::Privacy.new(terms: ["Sakura Elementary"])
    desk = Mio::TaskDesk.new(db: @db, privacy: privacy)
    plain = desk.create({ "question" => "Weather in Tokyo on December 14, 2026", "urls" => [] })
    school = desk.create({ "question" => "Winter break at Sakura Elementary", "urls" => [] })
    phone = Mio::TaskDesk.new(db: @db).create({ "question" => "Who has the number 090-1234-5678", "urls" => [] })
    assert_equal [%i[declassified_read], %i[internal_read], %i[internal_read]], [plain, school, phone].map { @db.task_attribute(_1["id"]) }
    assert_equal ["declassified_read"], plain["attribute"]
    # Each change, with what caused it.
    moves = ->(id) { changes(id).map { _1["detail"].values_at("cause", "from", "to") } }
    assert_equal [["created", [], ["internal_read"]], ["declassify", ["internal_read"], ["declassified_read"]]], moves.(plain["id"])
    assert_equal [["created", [], ["internal_read"]]], moves.(school["id"])
    # Audited with what was found, never what it was.
    audit = @db.audit(kind: "declassify")
    assert_equal [plain, school, phone].map { _1["id"] }, audit.map { _1["task_id"] }
    assert_equal [[true, nil], [false, "private_term"], [false, "phone_number"]], audit.map { _1["detail"].values_at("declassified", "found") }
    stored = JSON.generate(@db.audit)
    ["Sakura", "sakura", "090", "Tokyo", "Winter"].each { refute_includes stored, _1 }
  end

  # A task whose judgment cannot be audited is not queued, nor its job.
  def test_a_task_not_audited_is_not_queued
    woken = 0
    desk = Mio::TaskDesk.new(db: @db, on_queued: -> { woken += 1 })
    @db.define_singleton_method(:add_audit) { |**| raise SQLite3::IOException, "disk I/O error" }
    assert_raises(SQLite3::IOException) { desk.create({ "question" => "Weather in Tokyo", "urls" => [] }) }
    assert_empty @db.tasks
    assert_nil @db.jobs.claim
    assert_equal 0, woken
  end

  # A task that holds the user's data does not run on an endpoint not
  # marked private: it fails before anything is sent.
  def test_a_task_holding_the_users_data_needs_an_internal_llm
    reader = Mio::Mindsets::Mindset.new(name: "reader", description: "Reads pages", tools: %w[web_fetch], llm: "cloud")
    llm, id = run_as(reader, answer("Done"), attribute: %i[internal_read])
    assert_empty llm.requests
    assert_equal "failed", @db.task(id)["status"]
    assert_includes @db.task(id)["error"], "this task is in internal_read"
    denied = @db.audit(kind: "llm_denied")
    assert_equal [id], denied.map { _1["task_id"] }
    assert_equal ["reader", "external", ["internal_read"]], denied.first["detail"].values_at("mindset", "llm", "attribute")
    refute_nil denied.first["session"]
    llm, id = run_as(reader, answer("Done"), attribute: %i[declassified_read])
    assert_equal [1, "done"], [llm.requests.size, @db.task(id)["status"]]
  end

  # The URL the user gave is fetched as it is; one that a page or a search
  # gave is chosen by the model, so it counts as a query.
  def test_where_a_url_came_from_decides_what_fetching_it_does
    reader = Mio::Mindsets::Mindset.new(name: "reader", description: "Reads pages", tools: %w[web_fetch])
    llm, id = run_as(reader, tool_call("web_fetch", { "url" => "https://w.example/tenki" }), answer("Done"),
                     urls: ["https://w.example/tenki"], attribute: %i[internal_read])
    assert_equal %i[external_fetch internal_read], @db.task_attribute(id)
    # The change is kept with the call that made it, not its arguments.
    change = changes(id).last
    call_id = llm.requests[1][:messages].find { _1["tool_calls"] }["tool_calls"].first["id"]
    assert_equal [call_id, "tool_call", "web_fetch", ["external_fetch"], ["internal_read"], %w[external_fetch internal_read]],
                 [change["tool_call_id"], *change["detail"].values_at("cause", "tool", "ops", "from", "to")]
    refute_includes JSON.generate(change), "w.example"

    llm, id = run_as(reader, tool_call("web_fetch", { "url" => "https://other.example/" }), answer("Done"), attribute: %i[internal_read])
    assert_match "external_query cannot be done in internal_read", results(llm).first
    assert_equal %i[internal_read], @db.task_attribute(id)
    assert_empty changes(id)
    # Audited with the call, not its arguments.
    denied = @db.audit(kind: "tool_denied")
    assert_equal [id], denied.map { _1["task_id"] }
    assert_equal ["web_fetch", ["external_query"], ["internal_read"]], denied.first["detail"].values_at("tool", "ops", "attribute")
    call_id = llm.requests[1][:messages].find { _1["tool_calls"] }["tool_calls"].first["id"]
    assert_equal call_id, denied.first["tool_call_id"]
    refute_includes JSON.generate(denied), "other.example"
  end

  def results(llm) = llm.requests.drop(1).map { _1[:messages].last["content"] }

  # What a call does moves the attribute on; a call that moves nothing
  # leaves no change behind. What was called is in the records only.
  def test_a_tasks_attribute_moves_with_what_its_calls_do
    records = Mio::Mindsets::Mindset.new(name: "records", description: "Reads the records", tools: %w[status read_mindsets])
    llm, id = run_as(records, tool_call("status", {}), tool_call("read_mindsets", {}), answer("Done"))
    refute_match "not authorized", results(llm).first
    assert_equal %i[internal_read], @db.task_attribute(id)
    assert_equal ["internal_read"], @db.task(id)["attribute"]
    refute @db.task(id).key?("history")
    assert_equal [%w[tool_call status]], changes(id).map { _1["detail"].values_at("cause", "tool") }
  end

  def test_a_call_not_authorized_is_not_run
    # On an endpoint not marked data: private, the user's data may not come in.
    records = Mio::Mindsets::Mindset.new(name: "records", description: "Reads the records", tools: %w[status], llm: "cloud")
    llm, id = run_as(records, tool_call("status", {}), answer("Done"))
    assert_match "Error: not authorized: internal_read cannot be done here", results(llm).first
    assert_equal F::NOTHING, @db.task_attribute(id)
  end

  # The user's data and the Web in one Mindset: it searches first, then
  # reads the records; once it has, it may not search again.
  def test_a_task_that_read_the_users_data_does_not_query_outside
    both = Mio::Mindsets::Mindset.new(name: "both", description: "Reads and searches", tools: %w[status], toolsets: [TAVILY.toolset])
    llm, id = run_as(both, tool_call("web_search", { "query" => "a" }), tool_call("status", {}),
                     tool_call("web_search", { "query" => "b" }), answer("Done"))
    first, second, third = results(llm)
    refute_match "not authorized", first
    refute_match "not authorized", second
    assert_equal "Error: not authorized: external_query cannot be done in internal_read, which this task is in.", third
    assert_equal %i[external_query internal_read], @db.task_attribute(id)
  end
end
