require_relative "test_helper"

class OpenAICompatibleTest < Minitest::Test
  include TestHelpers

  # Stand-in: the real conversion, a queued OpenAI-style response per call.
  class FakeServer < Mio::OpenAICompatible
    attr_reader :bodies

    def initialize(*responses, **opts)
      super(url: "https://llm.example/v1", model: "m", timeout: 1, **opts)
      @responses = responses
      @bodies = []
    end

    private

    def post(body)
      @bodies << JSON.parse(JSON.generate(body))
      @responses.shift or raise "no more fake responses"
    end
  end

  def oa_tool_call(id, name, args)
    { "choices" => [{ "message" => { "role" => "assistant", "content" => nil,
                                     "tool_calls" => [{ "id" => id, "type" => "function",
                                                        "function" => { "name" => name, "arguments" => JSON.generate(args) } }] } }],
      "usage" => { "prompt_tokens" => 100, "completion_tokens" => 10 } }
  end

  def oa_answer(text) = { "choices" => [{ "message" => { "role" => "assistant", "content" => text } }], "usage" => {} }

  def test_agent_runs_on_openai_responses
    db = Mio::DB.new(":memory:")
    tools = Mio::Tools.new(db: db)
    old = db.add_message(role: "user", content: "Apparently it will be sunny tomorrow", speaker: "a@example.com")
    msg = db.add_message(role: "user", content: "What was tomorrow's weather we talked about?", speaker: "a@example.com")
    db.set_meta("history_start_id", msg["id"])
    db.enqueue(msg["id"])
    llm = FakeServer.new(
      oa_tool_call("call_a", "search_history", { "query" => "tomorrow weather" }),
      oa_tool_call("call_b", "read_history", { "before_id" => msg["id"] }),
      oa_answer("<think>Sounds sunny</think>It will be sunny tomorrow."),
      oa_answer("Tomorrow, it shall be sunny."),
      reasoning_effort: "medium", rewrite_reasoning_effort: "low",
    )
    agent = Mio::Agent.new(db: db, ollama: llm, tools: tools, persona: persona, config: default_config)
    assert_equal "Tomorrow, it shall be sunny.", agent.run(db.claim_job)
    assert_includes llm.bodies[1]["messages"].last["content"], old["content"]

    assert_equal %w[medium medium medium low], llm.bodies.map { _1["reasoning_effort"] }
    # The tool call goes back with JSON-string arguments, its result with the call's id.
    sent = llm.bodies[1]["messages"]
    assert_equal({ "id" => "call_a", "type" => "function", "function" => { "name" => "search_history", "arguments" => '{"query":"tomorrow weather"}' } },
                 sent[-2]["tool_calls"].first)
    assert_equal "call_a", sent[-1]["tool_call_id"]
    assert_equal "tool", sent[-1]["role"]
    refute sent[-1].key?("tool_name")
    # Thinking is stripped from the draft before the rewrite.
    assert_equal({ "role" => "assistant", "content" => "It will be sunny tomorrow." }, llm.bodies.last["messages"][-2])
    # Prompt cache: every request starts with the same system prompt and tools.
    assert_equal 1, llm.bodies.map { [_1["messages"].first, _1["tools"]] }.uniq.size
  end

  def test_reasoning_effort_not_sent_by_default
    llm = FakeServer.new(oa_answer("a"))
    llm.chat(messages: [{ "role" => "user", "content" => "x" }], think: true)
    refute llm.bodies.first.key?("reasoning_effort")
  end

  def test_authorization_header_only_with_a_key
    with_key = Mio::OpenAICompatible.new(url: "https://x/v1", model: "m", timeout: 1, api_key: "tok")
    assert_equal "Bearer tok", with_key.send(:headers)["Authorization"]
    [nil, ""].each do |key|
      without = Mio::OpenAICompatible.new(url: "https://x/v1", model: "m", timeout: 1, api_key: key)
      refute without.send(:headers).key?("Authorization")
    end
  end

  def test_tool_results_without_ids_are_paired_by_position
    msgs = [
      { "role" => "assistant", "content" => "", "thinking" => "x",
        "tool_calls" => [{ "function" => { "name" => "a", "arguments" => { "q" => 1 } } },
                         { "function" => { "name" => "b", "arguments" => {} } }] },
      { "role" => "tool", "tool_name" => "a", "content" => "A" },
      { "role" => "tool", "tool_name" => "b", "content" => "B" },
    ]
    out = Mio::OpenAICompatible.to_openai(msgs)
    ids = out[0]["tool_calls"].map { _1["id"] }
    assert_equal ids, out[1..].map { _1["tool_call_id"] }
    assert_equal '{"q":1}', out[0]["tool_calls"][0]["function"]["arguments"]
    refute out[0].key?("thinking")
  end

  def test_response_normalization
    res = Mio::OpenAICompatible.from_openai(oa_tool_call("c1", "web_search", { "query" => "x" }))
    assert_equal({ "content" => "", "tool_calls" => [{ "id" => "c1", "function" => { "name" => "web_search", "arguments" => { "query" => "x" } } }] },
                 res["message"])
    bad = { "choices" => [{ "message" => { "tool_calls" => [{ "id" => "c", "function" => { "name" => "n", "arguments" => "{oops" } }] } }] }
    assert_equal({}, Mio::OpenAICompatible.from_openai(bad).dig("message", "tool_calls", 0, "function", "arguments"))
    assert_equal "Answer", Mio::OpenAICompatible.strip_thinking("Thinking…</think>\nAnswer")
    assert_equal "Answer", Mio::OpenAICompatible.strip_thinking("<think>a\nb</think>Answer")
    assert_equal "As is", Mio::OpenAICompatible.strip_thinking("As is")
  end

  def test_cost
    usage = { "prompt_tokens" => 1_000_000, "completion_tokens" => 1_000_000, "prompt_tokens_details" => { "cached_tokens" => 500_000 } }
    assert_in_delta 0.175 + 0.02 + 1.5, Mio::OpenAICompatible.cost(usage, { input: 0.35, cached_input: 0.04, output: 1.5 })
    assert_nil Mio::OpenAICompatible.cost(usage, nil)
  end

  def test_api_selection
    cfg = Mio::Config.new(config_values(llms: { local: { api: "openai", url: "https://api.together.xyz/v1", model: "m",
                                                           api_key_env: "TEST_LLM_KEY", timeout: 1, data: "private" } }),
                          env: { "TEST_LLM_KEY" => "secret" })
    io = StringIO.new
    client = Mio.llm(cfg.llm, logger: Logger.new(io))
    assert_instance_of Mio::OpenAICompatible, client
    assert_includes io.string, "name=local api=openai url=https://api.together.xyz/v1 model=m"
    refute_includes io.string, "secret"
    assert_instance_of Mio::Ollama, Mio.llm(default_config.llm)
  end
end
