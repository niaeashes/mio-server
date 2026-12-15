require_relative "test_helper"

class ToolsetStoreTest < Minitest::Test
  include TestHelpers
  H = Mio::HTTPToolset

  # What Mio might propose for the weather (Open-Meteo: no key; days come
  # as lists of one length).
  WEATHER = <<~YAML
    name: weather
    description: Daily weather forecasts by Open-Meteo
    origin: https://api.open-meteo.com
    traits:
      private_input: false
      effect: read
    tools:
      - name: forecast
        description: The daily forecast for a place, given its latitude and longitude.
        parameters:
          type: object
          properties:
            latitude: { type: number }
            longitude: { type: number }
          required: [latitude, longitude]
        request:
          method: GET
          path: /v1/forecast
          query:
            latitude: "{{args.latitude}}"
            longitude: "{{args.longitude}}"
            daily: temperature_2m_max,precipitation_probability_max
            timezone: auto
        response:
          items: daily
          fields:
            date: time
            high: temperature_2m_max
            rain_chance: precipitation_probability_max
  YAML

  FORECAST = JSON.generate(daily: { time: %w[2026-12-15 2026-12-16], temperature_2m_max: [12.1, 9.8],
                                    precipitation_probability_max: [10, 80] })

  def setup
    @db = Mio::DB.new(":memory:")
    @dir = Dir.mktmpdir
    @toolsets = H::Store.new(File.join(@dir, "toolsets"), reserved: Mio::Mindsets::TOOLSETS.map(&:name),
                                                          builtin_tools: Mio::Mindsets.catalog.map { _1.dig(:function, :name) })
    @mindsets = Mio::Mindsets::Store.new(File.join(@dir, "mindsets"), llms: { "local" => "private" },
                                         definable: -> { Mio::Mindsets::DEFINABLE.merge(@toolsets.active_all.to_h { [_1.name, _1.toolset] }) })
  end

  def teardown = FileUtils.rm_rf(@dir)

  def tools = Mio::Tools.new(db: @db, mindsets: @mindsets, toolsets: @toolsets)

  # Stands in for Net::HTTP.start.
  def with_http(reply)
    sent = []
    original = Net::HTTP.method(:start)
    Net::HTTP.define_singleton_method(:start) do |_host, _port, **_opts, &blk|
      blk.call(Struct.new(:sent, :reply) do
        def request(req) = (sent << req) && Struct.new(:code, :body).new("200", reply)
      end.new(sent, reply))
    end
    yield
    sent
  ensure
    Net::HTTP.define_singleton_method(:start, original)
  end

  # From the chat's proposal to a forecast in an outside job.
  def test_the_family_can_add_the_weather
    out = tools.call("propose_toolset", { "definition" => WEATHER }, { speaker: "Emma" })
    assert_includes out, "Proposed toolset weather (https://api.open-meteo.com; tools: forecast; no family data; effect: read)"
    assert_empty @toolsets.active_all
    assert_includes tools.status, "- weather (waiting for a family member's approval; tools: forecast)"
    # A mindset cannot use it before it is approved.
    args = { "name" => "forecaster", "description" => "Answers questions about the weather", "prompt" => "Find the forecast.",
             "toolsets" => %w[weather] }
    assert_includes tools.call("propose_mindset", args), "weather cannot be used"

    app = signed_in_app(db: @db, name: "Ken", hub: Mio::Hub.new, worker: nil, persona: persona, toolsets: @toolsets)
    status, _, body = app.call(Rack::MockRequest.env_for("/api/toolsets/proposed/weather/approve", method: "POST"))
    assert_equal 200, status
    t = JSON.parse(body.join)["toolset"]
    assert_equal ["Ken", %w[forecast], { "egress" => "external", "private_input" => false, "untrusted_output" => true, "effect" => "read" }],
                 t.values_at("approved_by", "tools", "traits")
    assert_includes tools.status, "- weather (active; tools: forecast)"

    assert_includes tools.call("propose_mindset", args), "Proposed mindset forecaster (outside; tools: forecast)"
    @mindsets.approve("forecaster", by: "Ken")
    forecaster = @mindsets.active("forecaster")
    assert_equal %w[forecast], forecaster.definitions.map { _1.dig(:function, :name) }

    # The Router may pick it; the job then calls the API the file describes.
    weather = @toolsets.active("weather")
    picked = Mio::Router.new(llm: FakeLLM.new(answer("forecaster"))).choose({ "question" => "Rain in Tokyo tomorrow?" },
                                                                                [forecaster, Mio::Mindsets::FAKE_OUTSIDE])
    assert_same forecaster, picked
    llm = FakeLLM.new(tool_call("forecast", { "latitude" => 35.68, "longitude" => 139.69 }),
                         answer("# Tokyo\n## Conclusion\nRain is likely on the 16th."))
    r = Mio::Research.new(llm: llm, http: { "weather" => H::Client.new(weather) }, fetcher: FakeFetcher.new, max_tool_steps: 3,
                          report_chars: 600, mindset: picked)
    sent = with_http(FORECAST) { r.run({ "question" => "Rain in Tokyo tomorrow?" }) }
    assert_equal "/v1/forecast?latitude=35.68&longitude=139.69&daily=temperature_2m_max%2Cprecipitation_probability_max&timezone=auto",
                 sent.first.path
    assert_nil sent.first["Authorization"]
    result = llm.requests.last[:messages].last["content"]
    assert_equal "1. 2026-12-15\n   12.1\n   10\n2. 2026-12-16\n   9.8\n   80", result
  end

  def test_only_from_a_family_message
    assert_includes tools.call("propose_toolset", { "definition" => WEATHER }, { message_id: 0 }), "only when replying"
    assert_equal "Error: propose_toolset cannot be used now", tools.call("propose_toolset", { "definition" => WEATHER }, { message_id: 0, tainted: true })
    assert_empty @toolsets.list
  end

  def test_what_cannot_be_proposed_or_approved
    bad = {
      WEATHER.sub("name: weather", "name: fetch") => "built in",
      WEATHER.sub("name: forecast", "name: web_fetch") => "web_fetch are built in",
      WEATHER.sub("origin: https://", "origin: http://") => "origin",
      "just text" => "not a YAML mapping",
      WEATHER.sub("  effect: read", "  effect: maybe") => "effect",
    }
    bad.each do |text, why|
      assert_includes assert_raises(H::Error, why) { @toolsets.propose(text) }.message, why
    end
    assert_empty @toolsets.list
    # Two active toolsets may not give the same tool.
    @toolsets.propose(WEATHER)
    @toolsets.approve("weather", by: "Ken")
    @toolsets.propose(WEATHER.sub("name: weather", "name: weather2"))
    e = assert_raises(H::Error) { @toolsets.approve("weather2", by: "Ken") }
    assert_includes e.message, "forecast"
  end

  # The files are the original: a hand edit is checked when it is read.
  def test_a_file_that_does_not_pass_is_listed_and_never_used
    @toolsets.propose(WEATHER)
    @toolsets.approve("weather", by: "Ken")
    path = File.join(@dir, "toolsets", "active", "weather.yml")
    File.write(path, File.read(path).sub("https://api.open-meteo.com", "http://api.open-meteo.com"))
    assert_nil @toolsets.active("weather")
    assert_empty @toolsets.active_all
    assert_includes @toolsets.list.first["error"], "origin"
    File.write(File.join(@dir, "toolsets", "active", "other.yml"), WEATHER.sub("name: weather", "name: something"))
    assert_includes @toolsets.list.find { _1["name"] == "other" }["error"], "defines \"something\""
  end

  def test_a_toolset_that_needs_a_key_can_ask_for_it_once_approved
    store = Mio::Credentials::Store.new(db: @db, cipher: Mio::Credentials::Cipher.new("k" * 32),
                                        slots: -> { @toolsets.active_all.filter_map(&:slot) })
    keyed = WEATHER.sub("traits:", "credential:\n  purpose: Weather API key\n  header: X-Api-Key\n  scheme:\ntraits:")
    @toolsets.propose(keyed)
    assert_nil store.slot("weather")
    @toolsets.approve("weather", by: "Ken")
    slot = store.slot("weather")
    assert_equal ["X-Api-Key", nil, "https://api.open-meteo.com"], [slot.header, slot.scheme, slot.origin]
    assert_equal "requested", store.request("weather")["status"]
    # status names it on the toolset, which is how the chat learns the name.
    out = Mio::Tools.new(db: @db, toolsets: @toolsets, credentials: store).status
    assert_includes out, "- weather (active; tools: forecast; credential: weather (asked for)): "
    assert_includes out, "1 needed by active toolsets: 1 asked for"
  end

  # A mailbox-like API: the family's data, mail written by others, at a
  # place that holds the data already. The family grants internal by
  # approving the file; the default is external.
  def test_an_internal_toolset_can_be_used_with_the_familys_data
    mailbox = WEATHER.sub("name: weather", "name: mailbox").sub("name: forecast", "name: find_mail")
                     .sub("  private_input: false", "  private_input: true\n  egress: internal")
    out = tools.call("propose_toolset", { "definition" => mailbox })
    assert_includes out, "touches the family's data; effect: read; the family's data may be sent there (egress internal)"
    assert_equal "internal", @toolsets.read("proposed", "mailbox").dig("traits", "egress") # shown when the family approves
    @toolsets.approve("mailbox", by: "Ken")
    assert_equal({ "egress" => "internal", "private_input" => true, "untrusted_output" => true, "effect" => "read" },
                 @toolsets.list.first["traits"])
    @toolsets.propose(YAML.dump(Mio::Practices.find("tavily").definition))
    @toolsets.approve("tavily", by: "Ken")

    inside = @mindsets.propose(name: "mail-digest", description: "Sums up the day's mail", prompt: "Sum it up.", toolsets: %w[mailbox],
                               llm: "local")
    assert_equal ["inside", "internal"], [inside.side, inside.traits["egress"]]
    e = assert_raises(ArgumentError) do
      @mindsets.propose(name: "mail-digest", description: "d", prompt: "p", toolsets: %w[mailbox tavily], llm: "local")
    end
    assert_includes e.message, "private input, untrusted output and external egress"
    assert_raises(H::Error) { @toolsets.propose(mailbox.sub("egress: internal", "egress: trusted")) }
    assert_equal "external", H.new(YAML.safe_load(WEATHER)).egress
  end

  def test_the_app_reads_declines_and_retires
    @toolsets.propose(WEATHER)
    app = signed_in_app(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona, toolsets: @toolsets)
    call = ->(path, method = "GET") { s, _, b = app.call(Rack::MockRequest.env_for(path, method: method)); [s, b.join] }
    status, body = call.("/api/toolsets")
    assert_equal [200, "proposed"], [status, JSON.parse(body)["toolsets"].first["state"]]
    refute JSON.parse(body)["toolsets"].first.key?("definition")
    assert_includes JSON.parse(call.("/api/toolsets/proposed/weather")[1])["toolset"]["definition"], "path: \"/v1/forecast\""
    assert_equal 204, call.("/api/toolsets/proposed/weather", "DELETE")[0]
    assert_equal 404, call.("/api/toolsets/proposed/weather/approve", "POST")[0]
    assert_empty @toolsets.list
  end
end
