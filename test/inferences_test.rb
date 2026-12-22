require_relative "test_helper"

class InferencesTest < Minitest::Test
  include TestHelpers

  # The real client, with the network replaced by a queued response.
  class FakeOpenAIServer < Mio::OpenAICompatible
    def initialize(*responses, model: "m", prices: nil)
      super(url: "https://llm.example/v1", model: model, timeout: 1, prices: prices)
      @responses = responses
    end

    private

    def post(_body)
      sleep 0.02
      @responses.shift
    end
  end

  def setup
    @db = Mio::DB.new(":memory:")
  end

  def test_openai_numbers_are_returned_and_recorded
    res = { "choices" => [{ "message" => { "content" => "x" } }], "usage" => { "prompt_tokens" => 300, "completion_tokens" => 40 } }
    llm = Mio::Inferences::Meter.new(FakeOpenAIServer.new(res), db: @db, name: "together")
    session = Mio::ID.new
    out = Mio::Inferences.with(session: session, stage: "route") { llm.chat(mindset: Mio::Mindsets::ROUTER, messages: [], think: false) }
    assert_equal "x", out.dig("message", "content")
    stats = out["stats"]
    assert_equal [300, 40], stats.values_at("input_tokens", "output_tokens")
    assert stats["duration_ms"] >= 20 # measured around the call
    assert_in_delta 40_000.0 / stats["generation_ms"], stats["tokens_per_second"], 0.01
    row = @db.inferences.first
    assert_equal [session, "route", "together", 300, 40, "m", 0, nil],
                 row.values_at("session_id", "stage", "llm", "input_tokens", "output_tokens", "model", "cached_tokens", "cost_usd")
    assert row["duration_ms"] >= 20
  end

  def test_openai_cost_is_recorded_from_prices_or_from_the_service
    prices = { input: 1.0, cached_input: 0.5, output: 2.0 }
    priced = { "choices" => [{ "message" => { "content" => "x" } }],
               "usage" => { "prompt_tokens" => 1000, "completion_tokens" => 100, "cached_tokens" => 400 } }
    reported = { "choices" => [{ "message" => { "content" => "x" } }],
                 "usage" => { "prompt_tokens" => 10, "completion_tokens" => 10, "cost" => 0.0123 } }
    chat = Mio::Mindsets::CHAT
    Mio::Inferences::Meter.new(FakeOpenAIServer.new(priced, model: "vendor/big", prices: prices), db: @db, name: "together")
                          .chat(mindset: chat, messages: [])
    # A service that reports the cost itself (OpenRouter): that is used, prices or not.
    Mio::Inferences::Meter.new(FakeOpenAIServer.new(reported, model: "other/small", prices: prices), db: @db, name: "router")
                          .chat(mindset: chat, messages: [])
    # No prices, no reported cost: not known.
    Mio::Inferences::Meter.new(FakeOpenAIServer.new(priced, model: "vendor/big"), db: @db, name: "free").chat(mindset: chat, messages: [])
    a, b, c = @db.inferences
    assert_equal ["vendor/big", 400], a.values_at("model", "cached_tokens")
    assert_in_delta (600 * 1.0 + 400 * 0.5 + 100 * 2.0) / 1_000_000, a["cost_usd"], 1e-12
    assert_in_delta 0.0123, b["cost_usd"], 1e-12
    assert_nil c["cost_usd"]
  end

  def test_usage_by_model
    add = lambda do |llm, model, at, inp, out, cost, cached: 0|
      @db.add_inference(llm: llm, model: model, started_at: at, input_tokens: inp, output_tokens: out, cached_tokens: cached,
                        cost_usd: cost)
    end
    add.("together", "vendor/big", "2026-11-30T23:00:00.000+09:00", 100, 10, 0.5)
    add.("together", "vendor/big", "2026-12-01T09:00:00.000+09:00", 1000, 100, 0.25, cached: 300)
    add.("together", "vendor/big", "2026-12-02T09:00:00.000+09:00", 2000, 200, 0.5)
    add.("together", "vendor/small", "2026-12-02T10:00:00.000+09:00", 50, 5, 0.01)
    add.("local", "qwen", "2026-12-03T10:00:00.000+09:00", 70, 7, nil)
    @db.add_inference(llm: "together", started_at: "2026-10-01T00:00:00.000+09:00", input_tokens: 9, output_tokens: 1) # no model

    month = @db.usage_by_model(since: "2026-12-01T00:00:00.000+09:00")
    assert_equal [["together", "vendor/big", 2, 3000, 300, 300, 2], ["together", "vendor/small", 1, 50, 0, 5, 1],
                  ["local", "qwen", 1, 70, 0, 7, 0]],
                 month.map { _1.values_at("llm", "model", "calls", "input_tokens", "cached_tokens", "output_tokens", "priced_calls") }
    assert_in_delta 0.75, month[0]["cost_usd"], 1e-12
    assert_nil month[2]["cost_usd"]

    all = @db.usage_by_model
    assert_equal [["together", "vendor/big", 3], ["together", "vendor/small", 1], ["local", "qwen", 1], ["together", nil, 1]],
                 all.map { _1.values_at("llm", "model", "calls") }
    assert_in_delta 1.25, all[0]["cost_usd"], 1e-12
  end

  def test_usage_in_the_status_api
    @db.add_inference(llm: "together", model: "vendor/big", started_at: "2026-11-30T23:00:00.000+09:00", cost_usd: 1.0)
    @db.add_inference(llm: "together", model: "vendor/big", started_at: "2026-12-10T09:00:00.000+09:00", cost_usd: 0.25)
    @db.add_inference(llm: "local", model: "qwen", started_at: "2026-12-10T10:00:00.000+09:00")
    clock = -> { Time.new(2026, 12, 14, 12, 0, 0, "+09:00") }
    links = [{ "llm" => "together", "url" => "https://billing.example/usage" }]
    app = signed_in_app(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona, clock: clock, usage_links: links)
    usage = with_tz("Asia/Tokyo") { JSON.parse(app.call(Rack::MockRequest.env_for("/api/status"))[2].join)["usage"] }

    month = usage["month"]
    assert_equal "2026-12-01T00:00:00.000+09:00", month["since"]
    assert_equal [2, 0.25, 1], month.values_at("calls", "cost_usd", "unpriced_calls")
    assert_equal [["together", "vendor/big", 1], ["local", "qwen", 1]], month["models"].map { _1.values_at("llm", "model", "calls") }
    all = usage["all"]
    assert_nil all["since"]
    assert_equal [3, 1.25, 1], all.values_at("calls", "cost_usd", "unpriced_calls")
    assert_equal links, usage["links"]
  end

  def test_usage_without_any_cost
    @db.add_inference(llm: "local", model: "qwen", started_at: Time.now.iso8601(3))
    app = signed_in_app(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona)
    usage = JSON.parse(app.call(Rack::MockRequest.env_for("/api/status"))[2].join)["usage"]
    assert_equal [1, nil, 1], usage["month"].values_at("calls", "cost_usd", "unpriced_calls")
    assert_equal [], usage["links"]
  end

  def with_tz(tz)
    before = ENV["TZ"]
    ENV["TZ"] = tz
    yield
  ensure
    ENV["TZ"] = before
  end

  def test_without_numbers_the_call_is_still_recorded_and_timed
    llm = Mio::Inferences::Meter.new(FakeLLM.new(answer("x")), db: @db, name: "local")
    llm.chat(mindset: Mio::Mindsets::CHAT, messages: [], think: false)
    row = @db.inferences.first
    assert_equal [nil, nil, "local", nil], row.values_at("session_id", "stage", "llm", "input_tokens")
    assert row["duration_ms"]
    # The context does not leak out of its block.
    Mio::Inferences.with(session: 1) { Mio::Inferences.with(stage: "route") { assert_equal({ session: 1, stage: "route" }, Mio::Inferences.context) } }
    assert_equal({}, Mio::Inferences.context)
  end

  # A model is called only as a Mindset: a call that names none reaches
  # nothing, and nothing is recorded.
  def test_a_call_that_names_no_mindset_is_refused
    fake = FakeLLM.new(answer("x"))
    llm = Mio::Inferences::Meter.new(fake, db: @db, name: "local")
    assert_raises(ArgumentError) { llm.chat(messages: []) }
    assert_raises(ArgumentError) { llm.chat(mindset: "chat", messages: []) }
    assert_empty fake.requests
    assert_empty @db.inferences
    llm.chat(mindset: Mio::Mindsets::CHAT, messages: [])
    assert_equal [nil], fake.requests.map { _1[:mindset] } # the client is not given it
  end

  def test_every_stage_of_a_round_is_recorded
    llm = ->(*answers) { Mio::Inferences::Meter.new(FakeLLM.new(*answers), db: @db, name: "local") }
    tools = Mio::Tools.new(db: @db, task_desk: Mio::TaskDesk.new(db: @db))
    say(chats_for(@db), "Look it up")
    chat = @db.jobs.claim
    agent = Mio::Agent.new(db: @db, llm: llm.(tool_call("status", {}), tool_call("start_task", { "question" => "q" }), answer("a")),
                           tools: tools, persona: persona, config: default_config)
    agent.run(chat)
    model = llm.(tool_call("web_fetch", { "url" => "https://x.example/" }), answer("Done"))
    outside = @db.jobs.claim
    outside_worker(db: @db, mindsets: StoreOf.new([WEB_READING]), llm: model).run(outside)
    got = @db.inferences.map { _1.values_at("session_id", "stage") }
    assert_equal [*[[chat["session"], "tools"]] * 3, [outside["session"], "tools"], [outside["session"], "tools"]], got
    # And they add up per task in the status the app reads.
    assert_equal [outside["session"], 2], @db.recent_tasks.first.values_at("session_id", "inferences")
  end
end
