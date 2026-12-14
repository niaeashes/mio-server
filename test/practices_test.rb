require_relative "test_helper"

class PracticesTest < Minitest::Test
  include TestHelpers
  P = Mio::Practices

  def setup
    @db = Mio::DB.new(":memory:")
    @dir = Dir.mktmpdir
    @hub = Mio::Hub.new
    @toolsets = Mio::HTTPToolset::Store.new(File.join(@dir, "toolsets"), reserved: Mio::Mindsets::TOOLSETS.map(&:name),
                                                                         builtin_tools: Mio::Mindsets.catalog.map { _1.dig(:function, :name) })
    @mindsets = Mio::Mindsets::Store.new(File.join(@dir, "mindsets"), llms: { "local" => "private" },
                                         definable: -> { Mio::Mindsets::DEFINABLE.merge(@toolsets.active_all.to_h { [_1.name, _1.toolset] }) })
    @credentials = Mio::Credentials::Store.new(db: @db, cipher: Mio::Credentials::Cipher.new("k" * 32),
                                               slots: -> { @toolsets.active_all.filter_map(&:slot) })
  end

  def teardown = FileUtils.rm_rf(@dir)

  def tools = Mio::Tools.new(db: @db, hub: @hub, toolsets: @toolsets, mindsets: @mindsets, credentials: @credentials)

  def follow(context = {}) = tools.call("follow_practice", { "name" => "tavily" }, { kind: "chat", speaker: "Emma" }.merge(context))

  def test_every_shipped_practice_loads
    all = P.all
    refute_empty all
    all.each do |p|
      refute_empty p.title, p.name
      refute_empty p.provides, p.name
      refute_empty p.guide, p.name
      assert_equal p.name, p.toolset.name if p.toolset
      p.mindsets.each { assert Mio::Mindsets::PRESETS.key?(_1["name"]) || _1["name"].match?(/\A[a-z]/) }
    end
  end

  # From a need to a practice: words, or a phrase of what it provides.
  def test_finding_a_practice_from_a_need
    assert_equal ["tavily"], P.search("I want Mio to search the web").map(&:name)
    assert_equal ["tavily"], P.search("ウェブ検索をできるようにして").map(&:name)
    assert_empty P.search("turn on the lights")
    out = tools.call("find_practices", { "need" => "search the web" }, { kind: "chat" })
    assert_includes out, "- tavily: Web search with Tavily (0 of 3 steps done)"
    assert_includes tools.call("find_practices", { "need" => "lights" }, { kind: "chat" }), "No practice matches"
  end

  # Each call takes the step Mio can take now and stops where the family acts.
  def test_following_the_tavily_practice_through
    out = follow
    assert_includes out, "Just now: Proposed the toolset tavily."
    assert_includes out, "- add the toolset tavily (https://api.tavily.com): waiting: a family member approves the toolset in the app"
    assert_includes out, "- enter the credential tavily (Web search (Tavily API key)): later"
    assert_includes out, "sign up at tavily.com" # the guide, for the family
    assert_equal "tavily", @toolsets.read("proposed", "tavily")["name"]

    out = follow # nothing Mio can do while it waits
    refute_includes out, "Just now"
    assert_includes out, "Now a family member approves the toolset in the app"

    @toolsets.approve("tavily", by: "Ken")
    out = follow
    form = @db.messages.last
    assert_equal ["credential_request", "tavily"], form.values_at("kind", "credential")
    assert_includes out, "- enter the credential tavily (Web search (Tavily API key)): waiting: a family member enters it in the form in the chat"

    @credentials.set("tavily", "tvly-0123456789", by: "Emma")
    out = follow
    assert_includes out, "Just now: Proposed the mindset research with tavily added."
    proposal = @mindsets.read("proposed", "research")
    assert_equal [%w[fetch tavily], "Emma", nil], proposal.values_at("toolsets", "proposed_by", "error")
    assert_equal Mio::Mindsets::RESEARCH.prompt, proposal["prompt"] # the preset's, with the toolset added
    assert_same Mio::Mindsets::RESEARCH, @mindsets.effective("research") # until it is approved

    @mindsets.approve("research", by: "Ken")
    out = follow
    assert_includes out, "Everything is set up."
    assert_includes tools.call("find_practices", { "need" => "web search" }, { kind: "chat" }), "(set up)"
    assert_equal %w[web_fetch web_search], @mindsets.effective("research").definitions.map { _1.dig(:function, :name) }
  end

  def test_only_when_replying_to_the_family
    assert_includes follow(heartbeat: true), "only when replying"
    assert_equal "Error: follow_practice cannot be used now", tools.call("follow_practice", { "name" => "tavily" }, { kind: "report" })
    assert_includes tools.call("follow_practice", { "name" => "nope" }, { kind: "chat" }), "no practice named nope"
    assert_empty @toolsets.list
  end

  # --- presets the family replaces ---

  def research_worker(router: nil, &factory)
    Mio::ResearchWorker.new(db: @db, research_factory: factory, documents: Mio::Documents.new(File.join(@dir, "documents")),
                            logger: Logger.new(File::NULL), mindsets: @mindsets, router: router)
  end

  def test_a_replaced_researcher_runs_tasks
    @toolsets.propose(YAML.dump(P.find("tavily").definition))
    @toolsets.approve("tavily", by: "Ken")
    @mindsets.propose(name: "research", description: "Researches with search", prompt: "Search, then read.", toolsets: %w[fetch tavily])
    @mindsets.approve("research", by: "Ken")
    @db.add_task(scope: "external", kind: "research", proposed: {}, origin: "chat")
    @db.cleanse_task(1, { "question" => "q", "queries" => [], "urls" => [] })
    @db.queue_task(1, job_kind: "research")
    used = []
    research_worker { |m| used << m; raise "stop" }.run(@db.claim_job(outside: true))
    assert_equal ["Search, then read."], used.map(&:prompt)
    assert_equal "research", @db.task(1)["mindset"]
  end

  def test_a_replacement_keeps_the_side_and_falls_back_when_it_breaks
    notes = Mio::Mindsets::Toolset.new(name: "notes", tools: %w[find_notes], egress: :none, private_input: true,
                                       untrusted_output: false, effect: :read)
    store = Mio::Mindsets::Store.new(File.join(@dir, "m2"), llms: { "local" => "private" }, definable: { "notes" => notes })
    e = assert_raises(ArgumentError) { store.propose(name: "research", description: "d", prompt: "p", toolsets: %w[notes], llm: "local") }
    assert_includes e.message, "replaces the preset research, which runs outside"

    @mindsets.propose(name: "router", description: "Picks", prompt: "Pick the cheapest.", toolsets: [])
    @mindsets.approve("router", by: "Ken")
    llm = FakeOllama.new(answer("research"))
    Mio::Router.new(llm: llm, mindsets: @mindsets).choose({ "question" => "q" }, [Mio::Mindsets::RESEARCH, Mio::Mindsets::ROUTER])
    assert_equal "Pick the cheapest.", llm.requests.first[:messages].first["content"]
    # Broken by hand: the preset runs again.
    path = File.join(@dir, "mindsets", "active", "router.md")
    File.write(path, File.read(path).sub("description: Picks", "description: ''"))
    assert_same Mio::Mindsets::ROUTER, @mindsets.effective("router")
  end
end
