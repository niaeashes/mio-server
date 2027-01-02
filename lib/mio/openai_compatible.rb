require "net/http"
require "json"
require "uri"

module Mio
  # Client for any OpenAI-compatible /chat/completions (Together AI, OpenRouter,
  # Ollama's /v1, ...), non-streaming. Takes messages in the internal form
  # and returns
  # { "message" => { "content", "tool_calls" } } in it.
  #
  # The internal form: { "role", "content" } messages; an assistant message
  # may have "tool_calls" ([{ "id", "function" => { "name",
  # "arguments" (a Hash) } }]); a tool result has "tool_call_id" (the
  # call's id, when it had one).
  class OpenAICompatible
    class Error < StandardError; end

    # url: base URL, e.g. https://api.together.xyz/v1 ("/chat/completions" is appended).
    # api_key: sent as "Authorization: Bearer"; omitted when empty.
    # reasoning_effort / rewrite_reasoning_effort: sent as reasoning_effort for
    #   think: true / false; omitted when empty.
    # prices: USD per 1M tokens, { input:, cached_input:, output: }, for the
    #   cost of each call (logged, and recorded for the usage).
    def initialize(url:, model:, timeout:, api_key: nil, reasoning_effort: nil, rewrite_reasoning_effort: nil,
                   prices: nil, logger: nil)
      raise Error, "llm url is not set" if url.to_s.empty?
      raise Error, "llm model is not set" if model.to_s.empty?
      @uri = URI.join(url.end_with?("/") ? url : "#{url}/", "chat/completions")
      @api_key = api_key
      @model = model
      @timeout = timeout
      @reasoning_effort = reasoning_effort
      @rewrite_reasoning_effort = rewrite_reasoning_effort
      @prices = prices
      @logger = logger
    end

    def chat(messages:, tools: nil, think: false)
      body = { model: @model, messages: self.class.to_openai(messages), stream: false }
      body[:tools] = tools if tools
      effort = think ? @reasoning_effort : @rewrite_reasoning_effort
      body[:reasoning_effort] = effort unless effort.to_s.empty?
      t0 = Inferences.monotonic_ms
      res = post(body)
      elapsed = Inferences.monotonic_ms - t0
      log_stats(res, think)
      self.class.from_openai(res).merge("stats" => self.class.stats(res, elapsed, model: @model, prices: @prices))
    end

    # Tokens from usage; the time is measured here (there is no separate
    # generation time, so the speed is over the whole call). The cost: see
    # call_cost.
    def self.stats(res, elapsed_ms, model: nil, prices: nil)
      usage = res["usage"] || {}
      cached = usage.empty? ? nil : cached_tokens(usage).to_i
      Inferences.stats(input_tokens: usage["prompt_tokens"], output_tokens: usage["completion_tokens"],
                       duration_ms: elapsed_ms, generation_ms: elapsed_ms, model: model, cached_tokens: cached,
                       cost_usd: usage.empty? ? nil : call_cost(usage, prices))
    end

    # USD for one call: the cost the service reports in usage, when it does
    # (OpenRouter's usage.cost), else from prices; nil when neither.
    def self.call_cost(usage, prices)
      reported = usage["cost"]
      return reported.to_f if reported.is_a?(Numeric)
      cost(usage, prices)
    end

    # Internal messages -> OpenAI messages. Tool results get the id of the
    # call they answer; calls without an id (e.g. from an endpoint that gives
    # none) get one derived from their position.
    def self.to_openai(messages)
      pending = []
      messages.each_with_index.map do |m, i|
        m = m.transform_keys(&:to_s)
        case m["role"]
        when "assistant"
          out = { "role" => "assistant", "content" => m["content"].to_s }
          calls = Array(m["tool_calls"])
          unless calls.empty?
            pending = []
            out["tool_calls"] = calls.each_with_index.map do |c, j|
              fn = c["function"] || {}
              id = c["id"] || "call_#{i}_#{j}"
              pending << id
              args = fn["raw_arguments"] || fn["arguments"] # what the model sent, when it was no JSON object
              { "id" => id, "type" => "function",
                "function" => { "name" => fn["name"], "arguments" => args.is_a?(String) ? args : JSON.generate(args || {}) } }
            end
          end
          out
        when "tool"
          { "role" => "tool", "tool_call_id" => m["tool_call_id"] || pending.shift || "call_unknown", "content" => m["content"].to_s }
        else
          { "role" => m["role"], "content" => m["content"].to_s }
        end
      end
    end

    # OpenAI response -> { "message" => { "content", "tool_calls" } }, with
    # arguments parsed and any thinking removed from the content.
    def self.from_openai(res)
      msg = res.dig("choices", 0, "message") || {}
      calls = Array(msg["tool_calls"]).map do |c|
        fn = c["function"] || {}
        args, raw = read_arguments(fn["arguments"])
        { "id" => c["id"], "function" => { "name" => fn["name"], "arguments" => args, "raw_arguments" => raw }.compact }.compact
      end
      out = { "content" => strip_thinking(msg["content"].to_s) }
      out["tool_calls"] = calls unless calls.empty?
      { "message" => out, "usage" => res["usage"] }
    end

    # A call's arguments as a Hash, and what the model sent when it was no
    # JSON object (raw: nil when it was, or nothing was sent): [args, raw].
    # The raw text is kept so the record says what the model gave, and its
    # call is not run with arguments it never gave (Tool.prepare).
    def self.read_arguments(args)
      return [args, nil] if args.is_a?(Hash)
      return [{}, nil] if args.nil? || args.to_s.strip.empty?
      parsed = (JSON.parse(args.to_s) rescue nil)
      parsed.is_a?(Hash) ? [parsed, nil] : [{}, args.to_s]
    end

    # Some models return their reasoning inline as <think>...</think>; the
    # opening tag may be missing when the template already started it.
    def self.strip_thinking(text)
      text = text.sub(/\A.*?<\/think>/m, "") if text.include?("</think>")
      text.gsub(/<think>.*?(<\/think>|\z)/m, "").strip
    end

    def self.cached_tokens(usage)
      usage["cached_tokens"] || usage.dig("prompt_tokens_details", "cached_tokens") || 0
    end

    # USD for one call; nil without prices.
    def self.cost(usage, prices)
      return nil unless prices
      prompt = usage["prompt_tokens"].to_i
      cached = cached_tokens(usage).to_i
      ((prompt - cached) * prices[:input] + cached * prices[:cached_input] + usage["completion_tokens"].to_i * prices[:output]) / 1_000_000.0
    end

    private

    def post(body)
      http = Net::HTTP.new(@uri.host, @uri.port)
      http.use_ssl = @uri.scheme == "https"
      http.open_timeout = 30
      http.read_timeout = @timeout
      http.write_timeout = 60
      req = Net::HTTP::Post.new(@uri, headers)
      req.body = JSON.generate(body)
      res = http.request(req)
      # What the endpoint said goes to the log only: an error ends up in a
      # task's error, which models read, and it was not checked (Endorse).
      unless res.is_a?(Net::HTTPSuccess)
        @logger&.warn("llm #{res.code}: #{res.body.to_s[0, 500]}")
        raise Error, "llm #{res.code}"
      end
      begin
        JSON.parse(res.body)
      rescue JSON::ParserError
        @logger&.warn("llm: the reply is not JSON: #{res.body.to_s[0, 500]}")
        raise Error, "llm: the reply is not JSON"
      end
    rescue Net::ReadTimeout, Net::OpenTimeout, Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::EHOSTUNREACH,
           OpenSSL::SSL::SSLError, SocketError => e
      raise Error, "llm: #{e.class}: #{e.message}"
    end

    def headers
      h = { "Content-Type" => "application/json" }
      h["Authorization"] = "Bearer #{@api_key}" unless @api_key.to_s.empty?
      h
    end

    def log_stats(res, think)
      return unless @logger
      usage = res["usage"] || {}
      cost = self.class.call_cost(usage, @prices)
      @logger.info(format(
        "llm think=%s prompt=%d tok (cached %d) completion=%d tok%s",
        think, usage["prompt_tokens"].to_i, self.class.cached_tokens(usage).to_i, usage["completion_tokens"].to_i,
        cost ? format(" cost=$%.5f", cost) : "",
      ))
      reason = res.dig("choices", 0, "finish_reason")
      @logger.warn("llm finish_reason=#{reason}") if reason == "length"
    end
  end
end
