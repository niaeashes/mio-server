module Mio
  # The record of every call to a model (the inferences table): which job,
  # which stage, which endpoint, how long, how many tokens, how fast.
  #
  # The inference clients (Ollama, OpenAICompatible) measure each call and
  # return the numbers in the response, as "stats" ({input_tokens,
  # output_tokens, duration_ms, generation_ms, tokens_per_second, model,
  # cached_tokens, cost_usd}). cost_usd is what the call cost in USD (nil:
  # not known, e.g. no prices set); the usage (DB#usage_by_model) adds these
  # up per endpoint and model. Meter
  # wraps a client and writes them down, with the job and the stage it
  # finds in the context that the code around the call set with
  # Inferences.with (per thread: the inside and the outside have their own).
  # The workers also put the job's session there, for the log (Logs).
  module Inferences
    STAGES = %w[tools rewrite cleanse research].freeze

    def self.context = Thread.current[:mio_inference] || {}

    # Runs the block with job_id / stage set (merged into the current ones).
    def self.with(**values)
      before = Thread.current[:mio_inference]
      Thread.current[:mio_inference] = context.merge(values)
      yield
    ensure
      Thread.current[:mio_inference] = before
    end

    # Changes values of the current context until its block ends (a job
    # joined into another session goes on logging there).
    def self.update(**values) = Thread.current[:mio_inference] = context.merge(values)

    # The stats of one call; tokens_per_second is output / generation time.
    # model: the model the client asked for; cached_tokens: input tokens
    # read from the provider's cache; cost_usd: nil when not known.
    def self.stats(input_tokens:, output_tokens:, duration_ms:, generation_ms:, model: nil, cached_tokens: nil, cost_usd: nil)
      gen = generation_ms&.positive? ? generation_ms : nil
      { "input_tokens" => input_tokens, "output_tokens" => output_tokens, "duration_ms" => duration_ms,
        "generation_ms" => generation_ms,
        "tokens_per_second" => output_tokens && gen ? (output_tokens * 1000.0 / gen).round(2) : nil,
        "model" => model, "cached_tokens" => cached_tokens, "cost_usd" => cost_usd }
    end

    def self.monotonic_ms = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)

    # A client that records every call. name: the endpoint's name in llms.
    class Meter
      attr_reader :name

      def initialize(llm, db:, name:, logger: nil)
        @llm = llm
        @db = db
        @name = name
        @logger = logger
      end

      def chat(**kw)
        started = Time.now
        t0 = Inferences.monotonic_ms
        res = @llm.chat(**kw)
        record(res, started, Inferences.monotonic_ms - t0)
        res
      end

      private

      # Never fails the call: the record is only a record.
      def record(res, started, elapsed)
        s = res.is_a?(Hash) && res["stats"].is_a?(Hash) ? res["stats"] : {}
        ctx = Inferences.context
        @db.add_inference(job_id: ctx[:job_id], stage: ctx[:stage], llm: @name, started_at: started.iso8601(3),
                          duration_ms: s["duration_ms"] || elapsed, input_tokens: s["input_tokens"],
                          output_tokens: s["output_tokens"], generation_ms: s["generation_ms"],
                          tokens_per_second: s["tokens_per_second"], model: s["model"],
                          cached_tokens: s["cached_tokens"], cost_usd: s["cost_usd"])
      rescue StandardError => e
        @logger&.error("could not record an inference: #{e.class}: #{e.message}")
      end
    end
  end
end
