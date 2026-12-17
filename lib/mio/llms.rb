module Mio
  # The inference endpoints (mio.yml's llms), and the one place that
  # chooses which of them an inference runs on. An inference needs one
  # that may be given what it is given: the kinds Flow allows
  # (Flow.llm_kinds). An endpoint marked data: private is internal; any
  # other, external. The one the conversation ran on before, when it may
  # (what was sent to it is cached there); else, for now, the first in
  # the file's order that may.
  class LLMs
    # No endpoint may be given it.
    class None < StandardError; end

    def self.kind(config) = config.private? ? :internal : :external

    # One endpoint, taken as one that may be given anything (a setup with
    # only it, as a test's).
    def self.single(endpoint) = Single.new(endpoint)

    Single = Data.define(:endpoint) do
      def for(_kinds, previous: nil) = endpoint
    end

    # configs: [Config::LLM], in the file's order. build: call(Config::LLM)
    # => the endpoint, made the first time it is chosen.
    def initialize(configs, build:)
      @configs = configs
      @build = build
      @endpoints = {}
      @mutex = Mutex.new
    end

    # The endpoint for an inference that may go to these kinds, or None.
    # previous: the name of the one the conversation ran on before (nil:
    # none).
    def for(kinds, previous: nil)
      may = @configs.select { kinds.include?(self.class.kind(_1)) }
      config = may.find { _1.name == previous } || may.first
      raise None, "no endpoint in llms may be given it (only an #{kinds.join(" or ")} one may)" unless config
      @mutex.synchronize { @endpoints[config.name] ||= @build.call(config) }
    end
  end
end
