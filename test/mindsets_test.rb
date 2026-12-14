require_relative "test_helper"

class MindsetsTest < Minitest::Test
  include TestHelpers
  M = Mio::Mindsets

  def names(defs) = defs.map { _1.dig(:function, :name) }

  def test_every_built_in_tool_is_in_exactly_one_toolset
    all = [M::RECORDS, M::SESSION, M::SCHEDULES, M::TASKS, M::MINDSETS, M::CREDENTIALS, M::FETCH].flat_map(&:tools)
    assert_equal names(M.catalog).sort, all.sort
    assert_equal all.uniq, all
  end

  # Stage 1 of the plan: the same lists as before, now as Mindsets.
  def test_the_built_in_mindsets_send_what_they_did_before
    assert_equal Mio::Tools::DEFINITIONS, M::CHAT.definitions
    assert_equal %w[status read_history search_history], names(M::REPORT.definitions)
    assert_equal Mio::Research::TOOLS, M::RESEARCH.definitions
    assert_equal Mio::Mindsets.read_file(File.join(Mio::Mindsets::DIR, "research.md")).last, M::RESEARCH.prompt
    assert_equal %w[fetch], M::RESEARCH.toolsets.map(&:name) # web search is a practice to follow
    assert_same M::REPORT, M.for_job("report")
    %w[chat heartbeat reminder].each { assert_same M::CHAT, M.for_job(_1) }
  end

  def test_inside_and_outside_follow_from_the_traits
    assert M::CHAT.private_input?
    refute M::CHAT.toolsets.any? { _1.egress == :external || _1.untrusted_output }
    refute M::RESEARCH.private_input?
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
    assert M::RESEARCH.taints?("web_fetch")
    refute M::CHAT.taints?("status")
    refute M::CHAT.taints?("nope")
    assert M::REPORT.tainted?
    refute M::CHAT.tainted?
    assert M::CHAT.tainted?(true)
  end

  def test_a_tainted_chat_job_cannot_change_anything
    db = Mio::DB.new(":memory:")
    tools = Mio::Tools.new(db: db)
    assert_equal %w[status read_history search_history], names(tools.definitions("chat", tainted: true))
    assert_equal "Error: edit_heartbeat cannot be used now", tools.call("edit_heartbeat", { "add" => "x" }, { kind: "chat", tainted: true })
    assert_equal "Error: create_task cannot be used now", tools.call("create_task", { "question" => "x" }, { kind: "chat", tainted: true })
  end
end
