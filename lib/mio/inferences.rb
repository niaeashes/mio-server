module Mio
  # Raised into a worker's thread when it gives its job up for a more
  # urgent one (Worker). It lands only while a model is being called
  # (Meter#chat); anywhere else it waits until the next call, or until the
  # job ends. Not a StandardError, so no rescue of the job's own catches it.
  class Preempted < Exception; end

  # The record of every call to a model (the inferences table).
  #
  # The inference clients return each call's numbers in the response as
  # "stats" (see .stats). Meter wraps a client and writes them down, with
  # the session and the stage that the code around the call set with
  # Inferences.with (per thread: each worker has its own). The session is
  # what the call is for (a task's, or the chat's); the log takes it too
  # (Logs). The workers also put the job's task there; Agent the tool call
  # being run (both for the audit, Audit).
  #
  # Every call to a model is made as a Mindset (Mindsets): a job's, or a
  # built-in one (chat, router). There is no other way to call a model:
  # the server hands out only Meters, and a Meter refuses a call that names
  # no Mindset.
  module Inferences
    STAGES = %w[tools route].freeze

    def self.context = Thread.current[:mio_inference] || {}

    # Runs the block with session / stage set (merged into the current ones).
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

      # mindset: the Mindset the call is made as (Mindsets::Mindset); it is
      # not passed on to the client.
      def chat(mindset:, **kw)
        raise ArgumentError, "a model is called only as a Mindset" unless mindset.is_a?(Mindsets::Mindset)
        started = Time.now
        t0 = Inferences.monotonic_ms
        res = Thread.handle_interrupt(Preempted => :immediate) { @llm.chat(**kw) }
        record(res, started, Inferences.monotonic_ms - t0)
        res
      end

      private

      # Never fails the call: the record is only a record.
      def record(res, started, elapsed)
        s = res.is_a?(Hash) && res["stats"].is_a?(Hash) ? res["stats"] : {}
        ctx = Inferences.context
        @db.add_inference(session: ctx[:session], stage: ctx[:stage], llm: @name, started_at: started.iso8601(3),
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
