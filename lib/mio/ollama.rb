require "net/http"
require "json"
require "uri"

module Mio
  # Minimal client for Ollama's /api/chat (non-streaming).
  # On the Ollama host, run Ollama with OLLAMA_HOST=<an address this server
  # reaches>:11434, and OLLAMA_MAX_LOADED_MODELS=1 and
  # OLLAMA_NUM_PARALLEL=1 so it does not swap; Agent's prompt layout relies on
  # that single prompt cache.
  class Ollama
    class Error < StandardError; end

    def initialize(url:, model:, num_ctx:, keep_alive:, timeout:, logger: nil)
      @uri = URI.join(url.end_with?("/") ? url : "#{url}/", "api/chat")
      @model = model
      @num_ctx = num_ctx
      @keep_alive = keep_alive
      @timeout = timeout
      @logger = logger
    end

    # Returns the parsed response; the reply is in ["message"], the numbers
    # of the call in ["stats"] (see Inferences).
    def chat(messages:, tools: nil, think: false)
      body = {
        model: @model,
        messages: messages,
        stream: false,
        think: think,
        keep_alive: @keep_alive,            # always explicit: default unloads after 5 min
        options: { num_ctx: @num_ctx },     # always explicit: default silently truncates
      }
      body[:tools] = tools if tools
      t0 = Inferences.monotonic_ms
      res = post(body)
      res["stats"] = self.class.stats(res, Inferences.monotonic_ms - t0, model: @model)
      log_stats(res, think)
      res
    end

    # From Ollama's own counters (durations in ns); elapsed when it gives none.
    # No cost: Ollama has no prices.
    def self.stats(res, elapsed_ms, model: nil)
      ms = ->(ns) { ns && (ns / 1_000_000.0).round }
      Inferences.stats(input_tokens: res["prompt_eval_count"], output_tokens: res["eval_count"],
                       duration_ms: ms.(res["total_duration"]) || elapsed_ms, generation_ms: ms.(res["eval_duration"]),
                       model: model)
    end

    private

    def post(body)
      http = Net::HTTP.new(@uri.host, @uri.port)
      http.use_ssl = @uri.scheme == "https"
      http.open_timeout = 30
      http.read_timeout = @timeout
      http.write_timeout = 60
      req = Net::HTTP::Post.new(@uri, "Content-Type" => "application/json")
      req.body = JSON.generate(body)
      res = http.request(req)
      raise Error, "ollama #{res.code}: #{res.body.to_s[0, 500]}" unless res.is_a?(Net::HTTPSuccess)
      JSON.parse(res.body)
    rescue Net::ReadTimeout, Net::OpenTimeout, Errno::ECONNREFUSED, Errno::EHOSTUNREACH, SocketError => e
      raise Error, "ollama: #{e.class}: #{e.message}"
    end

    def log_stats(res, think)
      return unless @logger
      ns = 1_000_000_000.0
      @logger.info(format(
        "ollama think=%s prompt=%d tok (%.1fs) eval=%d tok (%.1fs) total=%.1fs",
        think, res["prompt_eval_count"].to_i, res["prompt_eval_duration"].to_i / ns,
        res["eval_count"].to_i, res["eval_duration"].to_i / ns, res["total_duration"].to_i / ns,
      ))
    end
  end
end
