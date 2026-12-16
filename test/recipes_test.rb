require_relative "test_helper"
require_relative "mcp_toolset_test" # its FakeServer

class RecipesTest < Minitest::Test
  include TestHelpers

  def setup
    @db = Mio::DB.new(":memory:")
    @dir = Dir.mktmpdir
    @toolsets = Mio::HTTPToolset::Store.new(File.join(@dir, "toolsets"), builtin_tools: Mio::Tool.names)
    @credentials = Mio::Credentials::Store.new(db: @db, cipher: Mio::Credentials::Cipher.new("k" * 32),
                                               slots: -> { @toolsets.active_all.filter_map(&:slot) })
    @mindsets = Mio::Mindsets::Store.new(File.join(@dir, "mindsets"), llms: { "local" => "private", "cloud" => "public" },
                                         default_llm: "local", credentials: @credentials,
                                         toolsets: -> { @toolsets.active_all.to_h { [_1.name, _1.toolset] } })
    @mindsets.seed
    @tools = Mio::Tools.new(db: @db, mindsets: @mindsets, toolsets: @toolsets, credentials: @credentials, chats: chats_for(@db))
  end

  def teardown = FileUtils.rm_rf(@dir)

  def recipe = Mio::Recipes.read("web-research")

  # The definition the recipe gives, as it is.
  def definition = recipe[/```yaml\n(.*?)```/m, 1]

  def web_research(**kw)
    { "name" => "web-research", "description" => "Looks things up on the Web", "prompt" => "Answer from the Web.",
      "tools" => %w[web_fetch], "toolsets" => %w[tavily] }.merge(kw)
  end

  def test_the_recipes_are_listed_and_read
    assert_includes Mio::Recipes.list.map(&:first), "web-research"
    assert_equal "Recipes (read one with read_recipe(name)):\n" \
                 "- web-research: Looking things up on the Web (search, read the pages found, answer with where it was found; " \
                 "the user needs to get an API key for the web search service)", @tools.read_recipe("")
    assert_equal recipe, @tools.read_recipe("web-research")
    assert_includes @tools.read_recipe("nope"), "there is no recipe named nope"
    assert_includes @tools.read_recipe("../mindsets/router"), "there is no recipe"
    assert_equal "web-research", Mio::Recipes.get("web-research").name
    assert_nil Mio::Recipes.get("../web-research")
    # Only the router and the assistant read them: not the chat.
    assert_includes @tools.call("read_recipe", {}, { mindset: "chat" }), "cannot be used now"
  end

  # What the users choose is a step like any other: the recipe says to ask
  # them, with what each option is, costs, and which is recommended.
  def test_the_recipe_asks_which_service_in_its_steps
    step = recipe[/^2\. Ask the users.*?(?=^3\. )/m]
    assert_includes step, "with ask_user"
    assert_includes step, "recommend Tavily"
    %w[Tavily Exa Brave].each { assert_includes step, "- #{_1}" }
    assert_includes step, "needs a credit card"
  end

  # Each service's definition saves as it is, with a credential named
  # after it; their tools do not clash, so any of them can be added later.
  def test_every_search_service_of_the_recipe_saves
    defs = recipe.scan(/```yaml\n(.*?)```/m).flatten
    assert_equal %w[tavily exa brave], defs.map { _1[/\Aname: (\S+)/, 1] }
    defs.each { assert_includes @tools.save_toolset(_1), "Saved toolset #{_1[/\Aname: (\S+)/, 1]}" }
    assert_equal({ "brave" => %w[brave_search], "exa" => %w[exa_search], "tavily" => [] },
                 @toolsets.active_all.to_h { [_1.name, _1.tools.keys] })
    assert_equal %w[brave exa tavily], @toolsets.active_all.map { _1.slot.name }
  end

  # The chat is told of the skills in load_skill's description, and reads
  # one whole.
  def test_the_skills_are_listed_and_read
    assert_equal ["can-mio-do-this"], Mio::Skills.list.map(&:first)
    listed = Mio::Tool.find("load_skill").description
    assert_match(/^- can-mio-do-this: When the user asks whether Mio can do something/, listed)
    out = @tools.call("load_skill", { "name" => "can-mio-do-this" }, { mindset: "chat" })
    assert out.start_with?("What Mio can do is what its Mindsets can do")
    refute_includes out, "description:" # without its front matter
    assert_includes @tools.call("load_skill", { "name" => "../recipes/web-research" }, { mindset: "chat" }), "there is no skill"
  end

  def with_server(server)
    original = Net::HTTP.method(:start)
    Net::HTTP.define_singleton_method(:start) { |*_args, **_opts, &blk| blk.call(server) }
    yield
  ensure
    Net::HTTP.define_singleton_method(:start, original)
  end

  def put_key(app, value)
    res = nil
    with_server(MCPToolsetTest::FakeServer.new) do
      res = app.call(Rack::MockRequest.env_for("/api/credentials/tavily", method: "PUT", input: JSON.generate(value: value)))
    end
    [res[0], JSON.parse(res[2].join)]
  end

  # A task to make Mio able to look things up goes to the assistant, which
  # reads the recipe, saves what it says and asks for the key, and waits
  # for it. The Mindset it made is pending until the key is entered and
  # works; then the setup goes on from what the server found, and ends.
  def test_the_assistant_follows_the_recipe
    task = @db.add_task(scope: "internal", proposed: {}, content: { "question" => "Make Mio able to look things up on the Web" },
                        status: "cleansed")
    @db.queue_task(task["id"], input: Mio::Prompts.task_input({ "question" => "Make Mio able to look things up on the Web" }))
    key = { "name" => "tavily", "about" => "An API key for Tavily web search.", "url" => "https://app.tavily.com" }
    llm = FakeLLM.new(
      tool_call("read_recipe", {}),
      tool_call("read_recipe", { "name" => "web-research" }),
      tool_call("save_toolset", { "definition" => definition }),
      tool_call("save_mindset", web_research),
      tool_call("request_credential", key),
      answer("Set up: Mio can look things up on the Web now."),
    )
    outside_worker(db: @db, llm: llm, tools: @tools, mindsets: @mindsets).run(@db.claim_job)

    # It waits for the key, without a worker; its task goes on.
    assert_equal ["running", "assistant"], @db.task(task["id"]).values_at("status", "mindset")
    job = @db.task_job(task["id"])
    assert_equal "waiting", job["status"]
    assert_equal 5, llm.requests.size
    assert_equal %w[ask_user status read_mindsets search_history read_messages request_credential read_recipe save_toolset save_mindset],
                 names(llm.requests.first[:tools])
    results = llm.requests.drop(1).map { _1[:messages].last["content"] }
    assert_includes results[0], "- web-research:"
    assert_includes results[1], "save_toolset"
    assert_includes results[2], "Saved toolset tavily (https://mcp.tavily.com; tools: none yet; does: external_query; needs the credential tavily"
    assert_includes results[2], "It is checked, and its tools listed from the server, once the user enters the credential tavily."
    assert_includes results[3], "Saved Mindset web-research (tools: web_fetch; toolsets: tavily). " \
                                "It cannot be used yet: waiting for the user to enter the key tavily."

    # Until the key is entered, the toolset has no tools, and the Mindset
    # is pending: not a candidate.
    assert_equal ["pending", "waiting for the user to enter the key tavily"], @mindsets.read("web-research").values_at("status", "pending")
    assert_equal %w[web_fetch], @mindsets.get("web-research").tool_names
    assert_equal %w[assistant], @mindsets.all.map(&:name)
    assert_includes @tools.read_mindsets, "- web-research (not usable yet: waiting for the user to enter the key tavily)"
    assert_includes @tools.status, "1 usable, 1 not usable yet"
    event = @db.events.find { _1["kind"] == "credential_requested" }
    assert_equal ["tavily", task["id"]], event["body"].values_at("credential", "task")

    # The user enters it: the server tries it (the tools are listed), the
    # Mindset is ready, and the setup goes on from how it went.
    app = signed_in_app(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona, credentials: @credentials, toolsets: @toolsets,
                        mindsets: @mindsets, chats: chats_for(@db))
    status, body = put_key(app, "tvly-0123456789abcdef")
    assert_equal [200, { "works" => true, "why_not" => nil }], [status, body["check"]]
    assert_equal %w[web-search ping], @toolsets.active("tavily").tools.keys
    assert_equal ["ready", nil], @mindsets.read("web-research").values_at("status", "pending")
    assert_equal %w[assistant web-research], @mindsets.all.map(&:name)
    assert_includes @tools.status, "- tavily (active; works; tools: web-search, ping; credential: tavily (set))"
    assert_equal "queued", @db.job(job["id"])["status"]
    result = @db.session_records([job["session"]]).last
    assert_equal ["tool", "request_credential"], result.values_at("role", "name")
    assert_includes result["content"], "Emma entered the key tavily, and it works: toolset tavily was checked with it. " \
                                       "Ready to be used now: web-research."
    set = @db.events.find { _1["kind"] == "credential_set" }
    assert_equal({ "credential" => "tavily", "by" => "Emma", "works" => true, "task" => task["id"] }, set["body"])
    assert_includes Mio::Tools.events_text([set]), "start nothing for it"

    # It goes on, and ends: its task is done when the Mindset is ready.
    outside_worker(db: @db, llm: llm, tools: @tools, mindsets: @mindsets).run(@db.claim_job)
    assert_equal "done", @db.task(task["id"])["status"]
    assert_includes llm.requests.last[:messages].last["content"], "and it works"
  end

  # A key the service does not take: the Mindset stays pending with why, and
  # the setup is told so; asked again, the value is erased and a new one
  # waited for.
  def test_a_key_that_is_not_accepted
    @tools.save_toolset(definition)
    @tools.save_mindset(web_research)
    task = @db.add_task(scope: "internal", proposed: {}, content: { "question" => "Set up" }, status: "cleansed")
    @db.queue_task(task["id"], input: "Set up")
    job = @db.claim_job
    context = { mindset: @mindsets.get("assistant"), job_id: job["id"], message_id: 0 }
    key = { "name" => "tavily", "about" => "An API key for Tavily.", "url" => "https://app.tavily.com" }
    @db.add_record(session_id: @db.new_session.tap { @db.set_job_session(job["id"], _1) }, job_id: job["id"], role: "assistant",
                   content: "", tool_calls: [{ "id" => "c1", "function" => { "name" => "request_credential", "arguments" => key } }])
    assert_same Mio::Tools::AWAIT, @tools.call("request_credential", key, context)

    refused = Class.new(MCPToolsetTest::FakeServer) do
      def request(_req) = MCPToolsetTest::FakeServer::Reply.new("401", "", {})
    end
    app = signed_in_app(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona, credentials: @credentials, toolsets: @toolsets,
                        mindsets: @mindsets, chats: chats_for(@db))
    res = nil
    with_server(refused.new) do
      res = app.call(Rack::MockRequest.env_for("/api/credentials/tavily", method: "PUT", input: JSON.generate(value: "wrong")))
    end
    why = "the key tavily was not accepted (HTTP 401)"
    assert_equal({ "works" => false, "why_not" => why }, JSON.parse(res[2].join)["check"])
    assert_equal ["pending", why], @mindsets.read("web-research").values_at("status", "pending")
    assert_equal %w[assistant], @mindsets.all.map(&:name)
    assert_includes @tools.status, "- tavily (active; does not work: #{why}"
    session = @db.job(job["id"])["session"]
    assert_includes @db.session_records([session]).last["content"], "Emma entered the key tavily, but it does not work: #{why}."

    # Asked again: set, but not working, so it is asked for anew.
    assert_same Mio::Tools::AWAIT, @tools.call("request_credential", key, context)
    assert_equal "requested", @credentials.list.first["status"]
  end

  # The user will not enter it: the card's button. The setup is told so.
  def test_a_key_the_user_will_not_enter
    @tools.save_toolset(definition)
    @tools.save_mindset(web_research)
    task = @db.add_task(scope: "internal", proposed: {}, content: { "question" => "Set up" }, status: "cleansed")
    @db.queue_task(task["id"], input: "Set up")
    llm = FakeLLM.new(tool_call("request_credential", { "name" => "tavily", "about" => "An API key.", "url" => "https://app.tavily.com" }),
                      answer("Not set up: no key was entered."))
    outside_worker(db: @db, llm: llm, tools: @tools, mindsets: @mindsets).run(@db.claim_job)
    job = @db.task_job(task["id"])
    assert_equal "waiting", job["status"]

    app = signed_in_app(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona, credentials: @credentials, toolsets: @toolsets,
                        mindsets: @mindsets, chats: chats_for(@db))
    decline = -> { app.call(Rack::MockRequest.env_for("/api/credentials/tavily/decline", method: "POST")) }
    status, _, body = decline.call
    assert_equal [200, "declined"], [status, JSON.parse(body.join)["credential"]["status"]]
    assert_equal 409, decline.call[0] # not waiting for a value any more
    assert_equal 404, app.call(Rack::MockRequest.env_for("/api/credentials/mail/decline", method: "POST"))[0]
    assert_equal ["pending", "the user chose not to enter the key tavily"], @mindsets.read("web-research").values_at("status", "pending")
    assert_includes @db.session_records([job["session"]]).last["content"], "Emma chose not to enter the key tavily."

    outside_worker(db: @db, llm: llm, tools: @tools, mindsets: @mindsets).run(@db.claim_job)
    assert_equal "done", @db.task(task["id"])["status"]
  end

  # An HTTP toolset is tried with the call its file names (check:) when
  # its key is entered; one whose check names no tool of its own is refused.
  def test_an_http_toolset_is_tried_with_its_check
    exa = recipe.scan(/```yaml\n(.*?)```/m).flatten.find { _1.start_with?("name: exa") }
    @tools.save_toolset(exa)
    assert_equal({ "tool" => "exa_search", "args" => { "query" => "web search" } }, @toolsets.active("exa").check)
    @tools.save_mindset(web_research("toolsets" => %w[exa]))
    assert_equal "waiting for the user to enter the key exa", @mindsets.read("web-research")["pending"]

    sent = []
    reply = Struct.new(:code, :body)
    server = Object.new
    server.define_singleton_method(:request) do |req|
      sent << req
      req["x-api-key"] == "good" ? reply.new("200", JSON.generate(results: [{ title: "T", url: "https://a.example/" }])) : reply.new("401", "")
    end
    setup = Mio::Setup.new(db: @db, toolsets: @toolsets, credentials: @credentials, mindsets: @mindsets)
    @credentials.request("exa")
    @credentials.set("exa", "bad", by: "Emma")
    with_server(server) { assert_equal "the key exa was not accepted (HTTP 401)", setup.key_entered("exa", by: "Emma").error }
    assert_equal "the key exa was not accepted (HTTP 401)", @mindsets.read("web-research")["pending"]
    @credentials.set("exa", "good", by: "Emma")
    with_server(server) { assert setup.key_entered("exa", by: "Emma").ok? }
    assert_equal "ready", @mindsets.read("web-research")["status"]
    assert_equal ["/search", "web search"], [sent.last.path, JSON.parse(sent.last.body)["query"]]

    assert_includes @tools.save_toolset("#{exa}".sub("tool: exa_search", "tool: nope")), "check.tool: one of its tools (exa_search)"
  end

  # What code decides is not undone by what a file says: a ready one that
  # lacks its key (removed, expired, or a hand edit) is pending when read.
  # Removing the key, or saving its toolset again, puts it back to pending.
  def test_a_ready_one_is_looked_at_as_it_is_read
    @tools.save_toolset(definition)
    @credentials.request("tavily")
    @credentials.set("tavily", "tvly-0123456789abcdef", by: "Emma")
    with_server(MCPToolsetTest::FakeServer.new) { @tools.save_mindset(web_research) } # checked now: its tools are listed
    assert_equal "ready", @mindsets.read("web-research")["status"]

    @credentials.revoke("tavily") # not through the app: the file still says ready
    assert_equal ["pending", "the key tavily was removed"], @mindsets.read("web-research").values_at("status", "pending")
    assert_equal %w[assistant], @mindsets.all.map(&:name)

    @credentials.request("tavily")
    @credentials.set("tavily", "tvly-0123456789abcdef", by: "Emma")
    assert_equal "ready", @mindsets.read("web-research")["status"]
    # A status written by hand is not a field anyone gives.
    assert_includes assert_raises(ArgumentError) { @mindsets.update("web-research", web_research.merge("status" => "ready")) }.message,
                    "unknown fields: status"

    # Saved again, the toolset is checked again; the Mindset follows.
    failing = Class.new(MCPToolsetTest::FakeServer) { def request(_req) = MCPToolsetTest::FakeServer::Reply.new("500", "", {}) }
    with_server(failing.new) { assert_includes @tools.save_toolset(definition), "It does not work yet: toolset tavily did not work" }
    assert_equal "pending", @mindsets.read("web-research")["status"]
    assert_match(/\Atoolset tavily did not work: tavily initialize: HTTP 500/, @mindsets.read("web-research")["pending"])
  end

  def test_saving_again_updates_and_what_does_not_pass_is_told
    assert_includes @tools.save_toolset(definition), "Saved toolset tavily"
    assert_includes @tools.save_toolset(definition), "Saved toolset tavily" # the same name again
    assert_includes @tools.save_toolset(definition.sub("type: mcp", "type: grpc")), "Error: type: http or mcp"
    assert_includes @tools.save_toolset(definition.sub("/mcp/", "/mcp/?tavilyApiKey=x")), "without a query"
    assert_includes @tools.save_toolset("just text"), "Error: the definition is not a YAML mapping"
    assert_equal %w[tavily], @toolsets.active_all.map(&:name)

    @tools.save_mindset(web_research)
    assert_includes @tools.save_mindset(web_research("description" => "Searches the Web")), "Saved Mindset web-research"
    assert_equal "Searches the Web", @mindsets.read("web-research")["description"]
    # The checks are the Store's: the user's data on an endpoint not marked private is refused.
    out = @tools.save_mindset(web_research("name" => "bad", "tools" => %w[read_messages], "llm" => "cloud"))
    assert_includes out, "Error: llm: its tools may do internal_read"
    assert_includes @tools.save_mindset(web_research("name" => "chat")), "Error: name: chat is built in"
    assert_nil @mindsets.read("bad")
  end

  def names(defs) = Array(defs).map { _1.dig(:function, :name) }
end
