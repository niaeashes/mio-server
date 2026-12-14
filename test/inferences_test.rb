require_relative "test_helper"

class InferencesTest < Minitest::Test
  include TestHelpers

  # The real clients, with the network replaced by a queued response.
  class FakeOllamaServer < Mio::Ollama
    def initialize(*responses)
      super(url: "http://ollama.example", model: "m", num_ctx: 1, keep_alive: "1m", timeout: 1)
      @responses = responses
    end

    private

    def post(_body) = @responses.shift
  end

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

  def test_ollama_numbers_are_returned_and_recorded
    res = { "message" => { "content" => "x" }, "prompt_eval_count" => 1200, "eval_count" => 50,
            "eval_duration" => 2_500_000_000, "total_duration" => 4_000_000_000 }
    llm = Mio::Inferences::Meter.new(FakeOllamaServer.new(res), db: @db, name: "local")
    out = Mio::Inferences.with(job_id: 7, stage: "tools") { llm.chat(messages: [], think: true) }
    # The client returns what it measured, not only logs it.
    assert_equal({ "input_tokens" => 1200, "output_tokens" => 50, "duration_ms" => 4000, "generation_ms" => 2500,
                   "tokens_per_second" => 20.0, "model" => "m", "cached_tokens" => nil, "cost_usd" => nil }, out["stats"])
    row = @db.inferences.first
    assert_equal [7, "tools", "local", 4000, 1200, 50, 2500, 20.0, "m", nil],
                 row.values_at("job_id", "stage", "llm", "duration_ms", "input_tokens", "output_tokens", "generation_ms",
                               "tokens_per_second", "model", "cost_usd")
    assert row["started_at"]
  end

  def test_openai_numbers_are_returned_and_recorded
    res = { "choices" => [{ "message" => { "content" => "x" } }], "usage" => { "prompt_tokens" => 300, "completion_tokens" => 40 } }
    llm = Mio::Inferences::Meter.new(FakeOpenAIServer.new(res), db: @db, name: "together")
    out = Mio::Inferences.with(job_id: 3, stage: "rewrite") { llm.chat(messages: [], think: false) }
    assert_equal "x", out.dig("message", "content")
    stats = out["stats"]
    assert_equal [300, 40], stats.values_at("input_tokens", "output_tokens")
    assert stats["duration_ms"] >= 20 # measured around the call
    assert_in_delta 40_000.0 / stats["generation_ms"], stats["tokens_per_second"], 0.01
    row = @db.inferences.first
    assert_equal [3, "rewrite", "together", 300, 40, "m", 0, nil],
                 row.values_at("job_id", "stage", "llm", "input_tokens", "output_tokens", "model", "cached_tokens", "cost_usd")
    assert row["duration_ms"] >= 20
  end

  def test_openai_cost_is_recorded_from_prices_or_from_the_service
    prices = { input: 1.0, cached_input: 0.5, output: 2.0 }
    priced = { "choices" => [{ "message" => { "content" => "x" } }],
               "usage" => { "prompt_tokens" => 1000, "completion_tokens" => 100, "cached_tokens" => 400 } }
    reported = { "choices" => [{ "message" => { "content" => "x" } }],
                 "usage" => { "prompt_tokens" => 10, "completion_tokens" => 10, "cost" => 0.0123 } }
    Mio::Inferences::Meter.new(FakeOpenAIServer.new(priced, model: "vendor/big", prices: prices), db: @db, name: "together")
                          .chat(messages: [])
    # A service that reports the cost itself (OpenRouter): that is used, prices or not.
    Mio::Inferences::Meter.new(FakeOpenAIServer.new(reported, model: "other/small", prices: prices), db: @db, name: "router")
                          .chat(messages: [])
    # No prices, no reported cost: not known.
    Mio::Inferences::Meter.new(FakeOpenAIServer.new(priced, model: "vendor/big"), db: @db, name: "free").chat(messages: [])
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
    @db.add_inference(llm: "together", started_at: "2026-10-01T00:00:00.000+09:00", input_tokens: 9, output_tokens: 1) # older row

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

  # An inferences table from before the model and cost were kept gets the
  # columns; its rows stay, with those NULL.
  def test_older_inferences_table_is_migrated
    Dir.mktmpdir do |dir|
      path = File.join(dir, "old.sqlite3")
      old = SQLite3::Database.new(path)
      old.execute(<<~SQL)
        CREATE TABLE inferences (id INTEGER PRIMARY KEY AUTOINCREMENT, job_id INTEGER, stage TEXT, llm TEXT NOT NULL,
          started_at TEXT NOT NULL, duration_ms INTEGER, input_tokens INTEGER, output_tokens INTEGER,
          generation_ms INTEGER, tokens_per_second REAL)
      SQL
      old.execute("INSERT INTO inferences (llm, started_at, input_tokens) VALUES ('local', '2026-12-01T00:00:00.000+09:00', 5)")
      old.close
      db = Mio::DB.new(path)
      db.add_inference(llm: "together", model: "m", started_at: "2026-12-02T00:00:00.000+09:00", cost_usd: 0.1)
      assert_equal [["local", nil, 5, nil], ["together", "m", nil, 0.1]],
                   db.inferences.map { _1.values_at("llm", "model", "input_tokens", "cost_usd") }
    end
  end

  def with_tz(tz)
    before = ENV["TZ"]
    ENV["TZ"] = tz
    yield
  ensure
    ENV["TZ"] = before
  end

  def test_without_numbers_the_call_is_still_recorded_and_timed
    llm = Mio::Inferences::Meter.new(FakeOllama.new(answer("x")), db: @db, name: "local")
    llm.chat(messages: [], think: false)
    row = @db.inferences.first
    assert_equal [nil, nil, "local", nil], row.values_at("job_id", "stage", "llm", "input_tokens")
    assert row["duration_ms"]
    # The context does not leak out of its block.
    Mio::Inferences.with(job_id: 1) { Mio::Inferences.with(stage: "cleanse") { assert_equal({ job_id: 1, stage: "cleanse" }, Mio::Inferences.context) } }
    assert_equal({}, Mio::Inferences.context)
  end

  def test_every_stage_of_a_round_is_recorded
    dir = Dir.mktmpdir
    llm = ->(*answers) { Mio::Inferences::Meter.new(FakeOllama.new(*answers), db: @db, name: "local") }
    cleanser = Mio::Privacy::Cleanser.new(rules: Mio::Privacy::Rules.new, llm: llm.(answer('{"verdict":"ok"}')))
    documents = Mio::Documents.new(dir)
    tools = Mio::Tools.new(db: @db, task_desk: Mio::TaskDesk.new(db: @db, cleanser: cleanser), documents: documents)
    msg = @db.add_message(role: "user", content: "Look it up")
    @db.enqueue(msg["id"])
    chat = @db.claim_job(outside: false)
    agent = Mio::Agent.new(db: @db, ollama: llm.(tool_call("create_task", { "question" => "q" }), answer("a"), answer("b")),
                           tools: tools, persona: persona, config: default_config)
    agent.run(chat)
    outside = llm.(answer("Got it"))
    research = @db.claim_job(outside: true)
    Mio::ResearchWorker.new(db: @db, documents: documents, logger: Logger.new(File::NULL),
                            research_factory: ->(_) { Mio::Research.new(llm: outside, search: nil, fetcher: nil, max_tool_steps: 1, report_chars: 600) })
                       .run(research)
    got = @db.inferences.map { _1.values_at("job_id", "stage") }
    assert_equal [[chat["id"], "tools"], [chat["id"], "cleanse"], [chat["id"], "tools"], [chat["id"], "rewrite"],
                  [research["id"], "research"]], got
  ensure
    FileUtils.rm_rf(dir)
  end
end
