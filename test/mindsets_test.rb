require_relative "test_helper"

class MindsetsTest < Minitest::Test
  include TestHelpers
  M = Mio::Mindsets

  def names(defs) = defs.map { _1.dig(:function, :name) }

  def test_every_built_in_tool_is_in_exactly_one_toolset
    all = M::TOOLSETS.flat_map(&:tools)
    assert_equal names(M.catalog).sort, all.sort
    assert_equal all.uniq, all
  end

  # Built in: chat (replies to the family), the assistant, the check of a
  # task's result, the stand-in for tasks no Mindset can do, and the router.
  # Looking things up is not built in: the family's Mindset does it.
  def test_the_built_in_mindsets
    assert_equal %w[create_task status fetch_events read_history search_history join_previous_session], names(M::CHAT.definitions)
    assert_equal %w[status fetch_events read_history search_history], names(M::CHAT.definitions(tainted: true))
    assert_equal "inside", M::CHAT.side
    assert_equal %w[create_task status read_history search_history join_previous_session propose_mindset propose_toolset
                    find_practices follow_practice request_credential], names(M::ASSISTANT.definitions)
    assert_equal %w[status read_history search_history], names(M::ASSISTANT.definitions(tainted: true))
    # The check has its judgement only, untrusted from the start, and still has it.
    assert_equal %w[judge_document], names(M::CHECK.definitions(tainted: true))
    refute M::CHECK.private_input?
    assert M::CHECK.tainted?
    assert_empty M::FAKE_OUTSIDE.definitions # no tool, no model
    assert_equal "outside", M::FAKE_OUTSIDE.side
    assert_equal %w[chat assistant check fake-outside-assistant router], M::BUILT_IN.map(&:name)
    assert_same M::CHECK, M.built_in("check")
    assert_nil M.built_in("report") # a cause, not a Mindset
  end

  # What leaves a job's result stays usable however tainted: a task's job
  # that read pages can still write what it found.
  def test_a_result_tool_outlives_taint
    m = M::Mindset.new(name: "m", toolsets: [M::FETCH, M::DOCUMENT])
    assert_equal %w[web_fetch write_document], m.tool_names(tainted: true)
    refute M::Mindset.new(name: "m", toolsets: [M::TASKS]).allowed?("create_task", tainted: true)
  end

  def test_inside_and_outside_follow_from_the_traits
    assert M::ASSISTANT.private_input?
    assert_equal "inside", M::ASSISTANT.side
    refute M::ASSISTANT.toolsets.any? { _1.egress == :external || _1.untrusted_output }
    refute WEB_SEARCH.private_input?
    assert_equal "outside", WEB_SEARCH.side
  end

  def test_private_input_untrusted_output_and_external_egress_together_are_refused
    e = assert_raises(ArgumentError) { M::Mindset.new(name: "bad", toolsets: [M::RECORDS, TAVILY.toolset]) }
    assert_includes e.message, "bad"
    # Untrusted input counts as untrusted output.
    fetch = M::Toolset.new(name: "post", tools: %w[x], egress: :external, private_input: false, untrusted_output: false, effect: :world)
    assert_raises(ArgumentError) { M::Mindset.new(name: "bad", toolsets: [M::RECORDS, fetch], untrusted_input: true) }
    M::Mindset.new(name: "ok", toolsets: [M::RECORDS, fetch]) # no untrusted output: allowed
  end

  def test_toolset_traits_are_checked
    assert_raises(ArgumentError) { M::Toolset.new(name: "t", tools: [], egress: :some, private_input: false, untrusted_output: false, effect: :read) }
    assert_raises(ArgumentError) { M::Toolset.new(name: "t", tools: [], egress: :none, private_input: false, untrusted_output: false, effect: :delete) }
  end

  def test_taint_leaves_read_tools_and_with_private_input_no_egress
    # A mailbox: the family's data, mail written by others (untrusted), at a
    # place that holds it already (internal). Reading it taints the job,
    # and the job may still read it.
    mail = M::Toolset.new(name: "mail", tools: %w[read_mail], egress: :internal, private_input: true, untrusted_output: true, effect: :read)
    m = M::Mindset.new(name: "m", toolsets: [M::RECORDS, M::TASKS, mail])
    assert_equal %w[status read_history search_history create_task read_mail], m.tool_names
    assert_equal %w[status read_history search_history read_mail], m.tool_names(tainted: true)
    refute m.allowed?("create_task", tainted: true)
    # Beside a place outside (external), it is refused outright.
    web = M::Toolset.new(name: "web", tools: %w[look_up], egress: :external, private_input: false, untrusted_output: false, effect: :read)
    assert_raises(ArgumentError) { M::Mindset.new(name: "bad", toolsets: [mail, web]) }
    # With family data and no untrusted output, an external one may sit beside; once tainted, it goes.
    calendar = M::Toolset.new(name: "calendar", tools: %w[read_calendar], egress: :internal, private_input: true, untrusted_output: false, effect: :read)
    m = M::Mindset.new(name: "m", toolsets: [calendar, web])
    assert_equal %w[read_calendar], m.tool_names(tainted: true)
    # Without family data, egress stays; anything with an effect does not.
    poster = M::Toolset.new(name: "poster", tools: %w[post], egress: :external, private_input: false, untrusted_output: true, effect: :world)
    out = M::Mindset.new(name: "out", toolsets: [TAVILY.toolset, M::FETCH, poster])
    assert_equal %w[web_search web_fetch], out.tool_names(tainted: true)
  end

  def test_a_tool_with_untrusted_output_taints
    assert WEB_SEARCH.taints?("web_fetch")
    refute M::ASSISTANT.taints?("status")
    refute M::ASSISTANT.taints?("nope")
    assert M::Mindset.new(name: "m", toolsets: [M::RECORDS], untrusted_input: true).tainted?
    refute M::ASSISTANT.tainted?
    assert M::ASSISTANT.tainted?(true)
  end

  def test_a_tainted_job_cannot_change_anything
    db = Mio::DB.new(":memory:")
    tools = Mio::Tools.new(db: db)
    assert_equal %w[status read_history search_history], names(tools.definitions("assistant", tainted: true))
    assert_equal "Error: create_task cannot be used now", tools.call("create_task", { "question" => "x" }, { tainted: true })
  end
end
