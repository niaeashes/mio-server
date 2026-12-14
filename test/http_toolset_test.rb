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
    @store ||= Mio::Credentials::Store.new(db: Mio::DB.new(":memory:"), cipher: Mio::Credentials::Cipher.new("k" * 32), slots: [TAVILY.slot])
    @store.request("tavily")
    @store.set("tavily", KEY, by: "Emma")
    H::Client.new(TAVILY, credentials: @store)
  end

  RESULTS = JSON.generate(results: [{ title: " Weather\n today ", url: "https://w.example/", content: "Sunny   all day. #{"Clear " * 60}", score: 0.9 },
                                    "not an item"])

  # The tavily practice defines the same tool that was built in (prompt cache).
  def test_the_tavily_practice_gives_the_same_tool_as_before
    before = { type: "function", function: { name: "web_search", description: "Searches the Web and returns a list of titles, URLs and summaries.",
                                             parameters: { type: "object", properties: { query: { type: "string", description: "Search terms" } },
                                                           required: ["query"] } } }
    assert_equal JSON.generate([before]), JSON.generate(TAVILY.definitions)
    t = TAVILY.toolset
    assert_equal ["tavily", %w[web_search], :external, false, true, :read, ["tavily"]],
                 [t.name, t.tools, t.egress, t.private_input, t.untrusted_output, t.effect, t.credentials]
    # The same slot as before, so a key entered then still opens.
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
    store = Mio::Credentials::Store.new(db: Mio::DB.new(":memory:"), cipher: Mio::Credentials::Cipher.new("k" * 32), slots: [TAVILY.slot])
    hosts, = with_http do
      e = assert_raises(H::Error) { H::Client.new(TAVILY, credentials: store).call("web_search", { "query" => "q" }) }
      assert_includes e.message, "ask for it in the chat"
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
    { "name" => "weather", "origin" => "https://api.weather.example", "traits" => { "private_input" => false, "effect" => "read" },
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
      { "traits" => { "effect" => "read" } } => "private_input",
      { "traits" => { "private_input" => false, "effect" => "delete" } } => "effect",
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
    mindset = Mio::Mindsets::Mindset.new(name: "m", toolsets: [d.toolset, Mio::Mindsets::FETCH])
    fetcher = FakeFetcher.new
    r = Mio::Research.new(llm: nil, http: { "weather" => client }, fetcher: fetcher, max_tool_steps: 3, report_chars: 600, mindset: mindset)
    state = { "allowed" => [], "fetched" => [], "titles" => {} }
    assert_equal "1. Tokyo\n   https://open.example/a\n   see https://other.example/b", r.call_tool("forecast", {}, state)
    assert_equal ["https://open.example/a"], state["allowed"]
    assert_equal "Tokyo", state["titles"]["https://open.example/a"]
    assert_includes r.call_tool("web_fetch", { "url" => "https://other.example/b" }, state), "cannot be fetched"
    assert_includes r.call_tool("web_fetch", { "url" => "https://open.example/a" }, state), "This is the body."
    assert_equal ["https://open.example/a"], fetcher.urls
  end

  def test_private_input_and_effect_are_the_files
    d = H.new(definition("traits" => { "private_input" => true, "effect" => "world" }))
    t = d.toolset
    assert_equal [true, :world, :external, true], [t.private_input, t.effect, t.egress, t.untrusted_output]
  end
end
