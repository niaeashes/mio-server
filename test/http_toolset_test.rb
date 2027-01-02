require_relative "test_helper"

class HTTPToolsetTest < Minitest::Test
  include TestHelpers
  H = Mio::HTTPToolset

  KEY = "tvly-0123456789abcdef"

  FakeHTTP = Struct.new(:sent, :reply, :code) do
    def request(req)
      sent << req
      Struct.new(:code, :body).new(code, reply)
    end
  end

  # Stands in for Net::HTTP.start: records where requests went and what they were.
  def with_http(reply = "{}", code: "200")
    sent = []
    hosts = []
    original = Net::HTTP.method(:start)
    Net::HTTP.define_singleton_method(:start) do |host, port, **_opts, &blk|
      hosts << [host, port]
      blk.call(FakeHTTP.new(sent, reply, code))
    end
    yield
    [hosts, sent]
  ensure
    Net::HTTP.define_singleton_method(:start, original)
  end

  # A client of the tavily toolset with its credential set.
  def tavily
    @store ||= Mio::Credentials::Store.new(db: Mio::DB.new(":memory:"), cipher: Mio::Secrets::Cipher.new("k" * 32), slots: [TAVILY.slot])
    @store.request("tavily")
    @store.set("tavily", KEY, by: "Emma")
    H::Client.new(TAVILY, credentials: @store)
  end

  RESULTS = JSON.generate(results: [{ title: " Weather\n today ", url: "https://w.example/", content: "Sunny   all day. #{"Clear " * 60}", score: 0.9 },
                                    "not an item"])

  def test_the_tavily_practice_defines_web_search
    expected = { type: "function", function: { name: "web_search", description: "Searches the Web and returns a list of titles, URLs and summaries.",
                                             parameters: { type: "object", properties: { query: { type: "string", description: "Search terms" } },
                                                           required: ["query"] } } }
    assert_equal JSON.generate([expected]), JSON.generate(TAVILY.definitions)
    t = TAVILY.toolset
    assert_equal ["tavily", %w[web_search], %i[external_query], ["tavily"]], [t.name, t.tools, t.ops, t.credentials]
    slot = TAVILY.slot
    assert_equal ["tavily", "tavily", "https://api.tavily.com", "Authorization", "Bearer"],
                 [slot.name, slot.toolset, slot.origin, slot.header, slot.scheme]
  end

  def test_a_call_becomes_the_request_the_file_gives
    hosts, sent = with_http(RESULTS) do
      got = tavily.call("web_search", { "query" => "tokyo weather", "extra" => "dropped" })
      assert_equal 1, got.size
      assert_equal ["Weather today", "https://w.example/"], got.first.values_at("title", "url")
      assert got.first["content"].start_with?("Sunny all day. Clear Clear")
      assert got.first["content"].end_with?("\n…(rest omitted)")
      assert_equal 300 + "\n…(rest omitted)".length, got.first["content"].length
    end
    assert_equal [["api.tavily.com", 443]], hosts
    req = sent.first
    assert_equal ["POST", "/search", "Bearer #{KEY}", "application/json"], [req.method, req.path, req["Authorization"], req["Content-Type"]]
    assert_equal({ "query" => "tokyo weather", "max_results" => 5, "search_depth" => "basic" }, JSON.parse(req.body))
  end

  def test_a_toolset_that_needs_a_credential_sends_nothing_without_it
    store = Mio::Credentials::Store.new(db: Mio::DB.new(":memory:"), cipher: Mio::Secrets::Cipher.new("k" * 32), slots: [TAVILY.slot])
    hosts, = with_http do
      e = assert_raises(H::Error) { H::Client.new(TAVILY, credentials: store).call("web_search", { "query" => "q" }) }
      assert_includes e.message, "ask the user for it with request_credential"
      assert_raises(H::Error) { H::Client.new(TAVILY).call("web_search", { "query" => "q" }) }
    end
    assert_empty hosts
  end

  def test_arguments_are_checked_against_the_parameters
    with_http(RESULTS) do
      assert_raises(H::Error) { tavily.call("web_search", {}) }
      assert_raises(H::Error) { tavily.call("web_search", { "query" => " " }) }
      assert_raises(H::Error) { tavily.call("web_search", { "query" => 3 }) }
      assert_raises(H::Error) { tavily.call("web_fetch", { "url" => "x" }) }
    end
  end

  def test_what_comes_back_must_be_what_the_file_expects
    { ["{}", "200"] => "not a list", ["oops", "200"] => "not JSON", ["{}", "429"] => "HTTP 429" }.each do |(body, code), why|
      with_http(body, code: code) do
        e = assert_raises(H::Error) { tavily.call("web_search", { "query" => "q" }) }
        assert_includes e.message, why
      end
    end
  end

  def definition(**over)
    { "name" => "weather", "origin" => "https://api.weather.example", "ops" => %w[external_query],
      "tools" => [{ "name" => "forecast", "parameters" => { "type" => "object", "properties" => { "city" => { "type" => "string" } } },
                    "request" => { "method" => "get", "path" => "/v1/forecast", "query" => { "q" => "{{args.city}}", "units" => "metric" } },
                    "response" => { "fields" => { "summary" => "today.summary", "high" => "today.high" } } }] }.merge(over)
  end

  def test_get_with_a_query_and_no_credential
    d = H.new(definition)
    assert_nil d.slot
    assert_empty d.toolset.credentials
    _, sent = with_http(JSON.generate(today: { summary: "Clear", high: 21 })) do
      assert_equal [{ "summary" => "Clear", "high" => 21 }], H::Client.new(d).call("forecast", { "city" => "Tokyo" })
    end
    req = sent.first
    assert_equal ["GET", "/v1/forecast?q=Tokyo&units=metric", nil], [req.method, req.path, req["Authorization"]]
    _, sent = with_http(JSON.generate(today: {})) { H::Client.new(d).call("forecast", {}) }
    assert_equal "/v1/forecast?units=metric", sent.first.path # a missing argument leaves its key out
  end

  def test_what_a_file_may_not_say
    bad = {
      { "origin" => "http://api.weather.example" } => "origin",
      { "origin" => "https://api.weather.example/v1" } => "origin",
      { "name" => "Weather" } => "name",
      { "ops" => %w[internal_read] } => "ops",
      { "ops" => %w[external_query delete] } => "ops",
      { "credential" => { "header" => "X\nY" } } => "credential",
    }
    bad.each { |over, why| assert_includes assert_raises(H::Error, over.inspect) { H.new(definition(**over)) }.message, why }
    tool = definition["tools"].first
    { "method" => "TRACE", "path" => "/x?y=1" }.each do |k, v|
      t = tool.merge("request" => tool["request"].merge(k => v))
      assert_raises(H::Error, k) { H.new(definition("tools" => [t])) }
    end
    assert_raises(H::Error) { H.new(definition("tools" => [tool, tool])) } # the same name twice
    # Only the model's arguments are put in; a field's limit is a number in the file.
    settings = tool.merge("response" => { "fields" => { "summary" => { "from" => "s", "max_chars" => "{{settings.chars}}" } } })
    assert_raises(H::Error) { H.new(definition("tools" => [settings])) }
  end

  # What a job may open next comes from fields the file marks as url, not
  # from any URL that happens to be in a reply.
  def test_only_fields_of_kind_url_open_the_way_to_web_fetch
    tool = definition["tools"].first.merge("response" => { "fields" => { "name" => { "from" => "name", "kind" => "title" },
                                                                          "page" => { "from" => "page", "kind" => "url" },
                                                                          "note" => "note" } })
    d = H.new(definition("tools" => [tool]))
    client = Struct.new(:definition) do
      def call(*) = [{ "name" => "Tokyo", "page" => "https://open.example/a", "note" => "see https://other.example/b" }]
    end.new(d)
    mindset = Mio::Mindsets::Mindset.new(name: "m", tools: %w[web_fetch], toolsets: [d.toolset])
    fetcher = FakeFetcher.new
    db = Mio::DB.new(":memory:")
    tools = web_tools(db, clients: { "weather" => client }, fetcher: fetcher)
    task = db.add_task(content: { "question" => "q", "urls" => [] })
    context = { mindset: mindset, task_id: task["id"] }
    assert_equal "Using a tool", mindset.tool("forecast").status
    assert_equal "1. Tokyo\n   https://open.example/a\n   see https://other.example/b", tools.call("forecast", {}, context)
    assert_equal ["https://open.example/a"], db.task(task["id"]).dig("state", "allowed") # kept on the task
    assert_includes tools.call("web_fetch", { "url" => "https://other.example/b" }, context), "cannot be fetched"
    assert_includes tools.call("web_fetch", { "url" => "https://open.example/a" }, context), "This is the body."
    assert_equal ["https://open.example/a"], fetcher.urls
    # A Mindset without the toolset cannot call it.
    assert_includes tools.call("forecast", {}, { mindset: WEB_READING, task_id: task["id"] }), "unknown tool"
  end

  # What a tool gave is cut as an MCP tool's text is; what was cut opens
  # nothing.
  def test_what_a_tool_gave_is_cut_to_the_toolsets_limit
    tool = definition["tools"].first.merge("response" => { "fields" => { "page" => { "from" => "page", "kind" => "url" },
                                                                          "note" => "note" } })
    d = H.new(definition("tools" => [tool]))
    client = Struct.new(:definition) do
      def call(*) = Array.new(200) { |i| { "page" => "https://open.example/#{i}", "note" => "x" * 100 } }
    end.new(d)
    mindset = Mio::Mindsets::Mindset.new(name: "m", tools: %w[web_fetch], toolsets: [d.toolset])
    db = Mio::DB.new(":memory:")
    task = db.add_task(content: { "question" => "q", "urls" => [] })
    out = web_tools(db, clients: { "weather" => client }).call("forecast", {}, { mindset: mindset, task_id: task["id"] })
    assert_operator out.length, :<, H::MAX_RESULT_CHARS + 200
    allowed = db.task(task["id"]).dig("state", "allowed")
    assert_includes allowed, "https://open.example/0"
    refute_includes allowed, "https://open.example/199" # cut off: not shown, not opened
    assert(allowed.all? { out.include?(_1) })
  end

  # The recipe web-research's definition named name.
  def from_recipe(name)
    text = Mio::Recipes.read("web-research").scan(/```yaml\n(.*?)```/m).flatten.find { _1.start_with?("name: #{name}\n") }
    H.new(YAML.safe_load(text))
  end

  def client_of(d, key)
    store = Mio::Credentials::Store.new(db: Mio::DB.new(":memory:"), cipher: Mio::Secrets::Cipher.new("k" * 32), slots: [d.slot])
    store.request(d.name)
    store.set(d.name, key, by: "Emma")
    H::Client.new(d, credentials: store)
  end

  # Exa's key goes bare in x-api-key; the start of each page's text comes back.
  def test_the_recipes_exa_search
    d = from_recipe("exa")
    assert_equal ["exa", "https://api.exa.ai", "x-api-key", nil], [d.slot.name, d.slot.origin, d.slot.header, d.slot.scheme]
    assert_equal %w[exa_search], d.tools.keys
    reply = JSON.generate(requestId: "r", results: [{ title: "Weather", url: "https://w.example/", publishedDate: "2026-12-01T00:00:00.000Z",
                                                      text: "Sunny #{"Clear " * 100}" }])
    hosts, sent = with_http(reply) do
      got = client_of(d, "exa-key-0123456789").call("exa_search", { "query" => "tokyo weather" })
      assert_equal [["Weather", "https://w.example/", "2026-12-01T00:00:00.000Z"]], got.map { _1.values_at("title", "url", "published") }
      assert got.first["content"].end_with?("\n…(rest omitted)")
    end
    assert_equal [["api.exa.ai", 443]], hosts
    req = sent.first
    assert_equal ["POST", "/search", "exa-key-0123456789", nil], [req.method, req.path, req["x-api-key"], req["Authorization"]]
    assert_equal({ "query" => "tokyo weather", "type" => "auto", "numResults" => 5, "contents" => { "text" => { "maxCharacters" => 1000 } } },
                 JSON.parse(req.body))
  end

  # Brave's key goes bare in X-Subscription-Token; results are under web.
  def test_the_recipes_brave_search
    d = from_recipe("brave")
    assert_equal ["brave", "https://api.search.brave.com", "X-Subscription-Token", nil],
                 [d.slot.name, d.slot.origin, d.slot.header, d.slot.scheme]
    assert_equal %w[brave_search], d.tools.keys
    reply = JSON.generate(type: "search", web: { type: "search", results: [{ title: "Weather", url: "https://w.example/",
                                                                                description: "Sunny all day.", age: "2 days ago" }] })
    hosts, sent = with_http(reply) do
      got = client_of(d, "brave-key-0123456789").call("brave_search", { "query" => "tokyo weather" })
      assert_equal [{ "title" => "Weather", "url" => "https://w.example/", "age" => "2 days ago", "content" => "Sunny all day." }], got
    end
    assert_equal [["api.search.brave.com", 443]], hosts
    req = sent.first
    assert_equal ["GET", "/res/v1/web/search?q=tokyo+weather&count=5&text_decorations=false", "brave-key-0123456789"],
                 [req.method, req.path, req["X-Subscription-Token"]]
  end

  def test_what_its_tools_do_is_the_files
    d = H.new(definition("ops" => %w[internal_read external_query external_write]))
    assert_equal %i[internal_read external_query external_write], d.toolset.ops
  end
end
