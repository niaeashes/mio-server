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

  # Built in: chat (replies to the user) and the router (chooses every
  # other job's Mindset). Every other Mindset is the Store's.
  def test_the_built_in_mindsets
    assert_equal %w[reply ask_choice create_task get_task answer_task status read_mindsets fetch_events search_history read_messages join_previous_session load_skill],
                 names(M::CHAT.definitions)
    assert_equal %w[status read_mindsets fetch_events search_history read_messages load_skill], names(M::CHAT.definitions(tainted: true))
    assert_equal "inside", M::CHAT.side
    assert_equal %w[read_recipe], names(M::ROUTER.definitions) # it names one, or proposes a recipe
    assert_equal "outside", M::ROUTER.side # nothing of the user's
    assert_equal %w[chat router], M::BUILT_IN.map(&:name)
    assert_same M::ROUTER, M.built_in("router")
    assert_nil M.built_in("assistant") # the Store's, like any other
    assert_nil M.built_in("report") # a cause, not a Mindset
  end

  # A tool that works only in the chat refuses in another job.
  def test_the_chats_own_tools_refuse_elsewhere
    m = M::Mindset.new(name: "m", toolsets: [M::EVENTS, M::SESSION])
    db = Mio::DB.new(":memory:")
    tools = Mio::Tools.new(db: db, sessions: Mio::Sessions.new(db: db))
    assert_equal "Error: events are only for the chat", tools.call("fetch_events", {}, { mindset: m, session: 1 })
    assert_equal "Error: only available when replying in chat", tools.call("join_previous_session", {}, { mindset: m, session: 1 })
    assert Mio::Tools.chat?({})
    assert Mio::Tools.chat?({ mindset: "chat" })
    refute Mio::Tools.chat?({ mindset: m })
  end

  # Taint leaves only what reads: a task's job that read pages keeps reading.
  def test_taint_leaves_what_reads
    m = M::Mindset.new(name: "m", toolsets: [M::FETCH])
    assert_equal %w[web_fetch], m.tool_names(tainted: true)
    refute M::Mindset.new(name: "m", toolsets: [M::TASKS]).allowed?("create_task", tainted: true)
  end

  def test_inside_and_outside_follow_from_the_traits
    assert M::CHAT.private_input?
    assert_equal "inside", M::CHAT.side
    refute M::CHAT.toolsets.any? { _1.egress == :external || _1.untrusted_output }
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
    # A mailbox: the user's data, mail written by others (untrusted), at a
    # place that holds it already (internal). Reading it taints the job,
    # and the job may still read it.
    mail = M::Toolset.new(name: "mail", tools: %w[read_mail], egress: :internal, private_input: true, untrusted_output: true, effect: :read)
    m = M::Mindset.new(name: "m", toolsets: [M::RECORDS, M::TASKS, mail])
    assert_equal %w[status read_mindsets search_history read_messages create_task get_task answer_task read_mail], m.tool_names
    assert_equal %w[status read_mindsets search_history read_messages read_mail], m.tool_names(tainted: true)
    refute m.allowed?("create_task", tainted: true)
    # Beside a place outside (external), it is refused outright.
    web = M::Toolset.new(name: "web", tools: %w[look_up], egress: :external, private_input: false, untrusted_output: false, effect: :read)
    assert_raises(ArgumentError) { M::Mindset.new(name: "bad", toolsets: [mail, web]) }
    # With user data and no untrusted output, an external one may sit beside; once tainted, it goes.
    calendar = M::Toolset.new(name: "calendar", tools: %w[read_calendar], egress: :internal, private_input: true, untrusted_output: false, effect: :read)
    m = M::Mindset.new(name: "m", toolsets: [calendar, web])
    assert_equal %w[read_calendar], m.tool_names(tainted: true)
    # Without user data, egress stays; anything with an effect does not.
    poster = M::Toolset.new(name: "poster", tools: %w[post], egress: :external, private_input: false, untrusted_output: true, effect: :world)
    out = M::Mindset.new(name: "out", toolsets: [TAVILY.toolset, M::FETCH, poster])
    assert_equal %w[web_search web_fetch], out.tool_names(tainted: true)
  end

  def test_a_tool_with_untrusted_output_taints
    assert WEB_SEARCH.taints?("web_fetch")
    refute M::CHAT.taints?("status")
    refute M::CHAT.taints?("nope")
    assert M::Mindset.new(name: "m", toolsets: [M::RECORDS], untrusted_input: true).tainted?
    refute M::CHAT.tainted?
    assert M::CHAT.tainted?(true)
  end

  def test_a_tainted_job_cannot_change_anything
    db = Mio::DB.new(":memory:")
    tools = Mio::Tools.new(db: db)
    assert_equal %w[status read_mindsets fetch_events search_history read_messages load_skill], names(tools.definitions("chat", tainted: true))
    assert_equal "Error: create_task cannot be used now", tools.call("create_task", { "question" => "x" }, { tainted: true })
  end
end
