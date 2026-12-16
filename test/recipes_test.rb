require_relative "test_helper"

class RecipesTest < Minitest::Test
  include TestHelpers

  def setup
    @db = Mio::DB.new(":memory:")
    @dir = Dir.mktmpdir
    @toolsets = Mio::HTTPToolset::Store.new(File.join(@dir, "toolsets"), reserved: Mio::Mindsets::TOOLSETS.map(&:name),
                                            builtin_tools: Mio::Mindsets.catalog.map { _1.dig(:function, :name) })
    @mindsets = Mio::Mindsets::Store.new(File.join(@dir, "mindsets"), llms: { "local" => "private", "cloud" => "public" },
                                         default_llm: "local",
                                         definable: -> { Mio::Mindsets.by_name.merge(@toolsets.active_all.to_h { [_1.name, _1.toolset] }) })
    @mindsets.seed
    @credentials = Mio::Credentials::Store.new(db: @db, cipher: Mio::Credentials::Cipher.new("k" * 32),
                                               slots: -> { @toolsets.active_all.filter_map(&:slot) })
    @tools = Mio::Tools.new(db: @db, mindsets: @mindsets, toolsets: @toolsets, credentials: @credentials, chats: chats_for(@db))
  end

  def teardown = FileUtils.rm_rf(@dir)

  def recipe = Mio::Recipes.read("web-research")

  # The definition the recipe gives, as it is.
  def definition = recipe[/```yaml\n(.*?)```/m, 1]

  def web_research(**kw)
    { "name" => "web-research", "description" => "Looks things up on the Web", "prompt" => "Answer from the Web.",
      "toolsets" => %w[tavily fetch] }.merge(kw)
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
    listed = Mio::Tools::DEFINITIONS.find { _1.dig(:function, :name) == "load_skill" }.dig(:function, :description)
    assert_match(/^- can-mio-do-this: When the user asks whether Mio can do something/, listed)
    out = @tools.call("load_skill", { "name" => "can-mio-do-this" }, { mindset: "chat" })
    assert out.start_with?("What Mio can do is what its Mindsets can do")
    refute_includes out, "description:" # without its front matter
    assert_includes @tools.call("load_skill", { "name" => "../recipes/web-research" }, { mindset: "chat" }), "there is no skill"
  end

  # A task to make Mio able to look things up goes to the assistant, which
  # reads the recipe, saves what it says and asks for the key; the Mindset
  # it made is a candidate for the next task, and the chat hears of the key.
  def test_the_assistant_follows_the_recipe
    task = @db.add_task(scope: "internal", proposed: {}, content: { "question" => "Make Mio able to look things up on the Web" },
                        status: "cleansed", requested_by: "Emma")
    @db.queue_task(task["id"], input: Mio::Prompts.task_input({ "question" => "Make Mio able to look things up on the Web" }))
    key = { "name" => "tavily", "about" => "An API key for Tavily web search.", "url" => "https://app.tavily.com" }
    llm = FakeLLM.new(
      tool_call("read_recipe", {}),
      tool_call("read_recipe", { "name" => "web-research" }),
      tool_call("save_toolset", { "definition" => definition }),
      tool_call("save_mindset", web_research),
      tool_call("request_credential", key),
      answer("Saved. The Tavily key is still needed."),
    )
    outside_worker(db: @db, llm: llm, tools: @tools, mindsets: @mindsets).run(@db.claim_job)

    assert_equal ["done", "assistant"], @db.task(task["id"]).values_at("status", "mindset")
    assert_equal %w[status read_mindsets search_history ask_user read_messages request_credential read_recipe save_toolset save_mindset],
                 names(llm.requests.first[:tools])
    results = llm.requests.drop(1).map { _1[:messages].last["content"] }
    assert_includes results[0], "- web-research:"
    assert_includes results[1], "save_toolset"
    assert_includes results[2], "Saved toolset tavily (https://mcp.tavily.com; tools: none yet; effect: read; needs the credential tavily"
    assert_includes results[2], "Its tools are listed from the server once the user enters the credential tavily."
    assert_includes results[3], "Saved Mindset web-research (toolsets: tavily, fetch; side: outside)"
    assert_includes results[4], "Asked the user for tavily"

    # Until the key is entered, the toolset has no tools: only reading pages.
    m = @mindsets.get("web-research")
    assert_equal %w[web_fetch], m.tool_names
    assert_equal %w[assistant web-research], @mindsets.all.map(&:name)
    event = @db.events.find { _1["kind"] == "credential_requested" }
    assert_equal ["tavily", task["id"], "Emma"], event["body"].values_at("credential", "task", "requested_by")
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
    # The checks are the Store's: the user's data beside the Web is refused.
    out = @tools.save_mindset(web_research("name" => "bad", "toolsets" => %w[records tavily]))
    assert_includes out, "Error: mindset bad: private input, untrusted output and external egress together"
    assert_includes @tools.save_mindset(web_research("name" => "chat")), "Error: name: chat is built in"
    assert_nil @mindsets.read("bad")
  end

  def names(defs) = Array(defs).map { _1.dig(:function, :name) }
end
