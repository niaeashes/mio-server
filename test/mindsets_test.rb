require_relative "test_helper"

class MindsetsTest < Minitest::Test
  include TestHelpers
  M = Mio::Mindsets

  def names(defs) = defs.map { _1.dig(:function, :name) }

  # A Mindset file names any built-in tool but the chat's own and those
  # every task's job has anyway; an unknown one is refused where the
  # Mindset is made.
  def test_the_tools_a_mindset_may_name
    assert_equal names(M.catalog) - %w[reply ask_choice fetch_events join_previous_session answer_task declassify_task endorse_task],
                 M.definable_tools
    assert_raises(ArgumentError) { M::Mindset.new(name: "m", tools: %w[nope]) }
    assert_equal %w[declassify_task endorse_task status], M.for_task(M::Mindset.new(name: "m", tools: %w[status])).tools.sort
  end

  # Built in: chat (replies to the user) and the router (chooses every
  # other job's Mindset). Every other Mindset is the Store's.
  def test_the_built_in_mindsets
    assert_equal %w[reply ask_choice start_task get_task answer_task status read_mindsets fetch_events search_history read_messages join_previous_session load_skill],
                 names(M::CHAT.definitions)
    assert_equal %w[read_recipe], names(M::ROUTER.definitions) # it names one, or proposes a recipe
    assert_empty M::ROUTER.may # nothing of the user's
    assert_equal %w[chat router], M::BUILT_IN.map(&:name)
    assert_same M::ROUTER, M.built_in("router")
    assert_nil M.built_in("assistant") # the Store's, like any other
    assert_nil M.built_in("report") # a cause, not a Mindset
  end

  # A tool that works only in the chat refuses in another job.
  def test_the_chats_own_tools_refuse_elsewhere
    m = M::Mindset.new(name: "m", tools: %w[fetch_events join_previous_session])
    db = Mio::DB.new(":memory:")
    tools = Mio::Tools.new(db: db, sessions: Mio::Sessions.new(db: db))
    assert_equal "Error: events are only for the chat", tools.call("fetch_events", {}, { mindset: m, session: 1 })
    assert_equal "Error: only available when replying in chat", tools.call("join_previous_session", {}, { mindset: m, session: 1 })
    assert Mio::Tools.chat?({})
    assert Mio::Tools.chat?({ mindset: "chat" })
    refute Mio::Tools.chat?({ mindset: m })
  end

  # What a Mindset's calls do: a built-in tool's own, a toolset's as its
  # file says. Whether one may run is decided as it is made (Flow), so
  # any toolsets may sit together.
  def test_what_its_calls_do
    mail = M::Toolset.new(name: "mail", tools: %w[read_mail], ops: %i[internal_read external_fetch])
    m = M::Mindset.new(name: "m", tools: %w[status start_task], toolsets: [mail, TAVILY.toolset])
    assert_equal %i[internal_read], m.ops_for("status")
    assert_equal %i[internal_read external_fetch], m.ops_for("read_mail", { "any" => 1 })
    assert_equal %i[external_query], m.ops_for("web_search")
    assert_nil m.ops_for("web_fetch") # not its tool
    assert_equal %i[internal_read internal_write external_fetch external_query], m.may
    assert_raises(ArgumentError) { M::Toolset.new(name: "t", tools: [], ops: %i[delete]) }
  end

  def test_a_tool_it_does_not_have_cannot_be_called
    db = Mio::DB.new(":memory:")
    tools = Mio::Tools.new(db: db)
    m = M::Mindset.new(name: "m", tools: %w[status])
    assert_equal "Error: start_task cannot be used now", tools.call("start_task", { "question" => "x" }, { mindset: m })
  end
end
