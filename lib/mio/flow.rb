module Mio
  # What a task has done, and what it may do next. Every tool call declares
  # the operations it does (Tool#ops); a task keeps the ones it has done
  # (its history, tasks.history), and a call is authorized only when none
  # of its operations is one that an operation in the history forbids, and
  # the task's LLM may still be given what the call brings in. A call that
  # is not authorized is not run: why becomes its result.
  #
  # declassify and endorse turn one operation into another, for data that
  # crosses into another task: what that task did with it is recorded as
  # the turned one. A task's own history is never turned.
  module Flow
    OPS = %i[
      internal_read external_fetch external_query
      internal_write external_write meta_write
      declassified_read endorsed_fetch endorsed_query
    ].freeze

    # Done once, none of these may be done after it. An endorsed query
    # still sends a query outside: what was read may not go out with it.
    FORBIDS = {
      internal_read: %i[external_query endorsed_query external_write],
      external_fetch: %i[external_write meta_write],
      external_query: %i[external_write meta_write],
    }.freeze

    # The LLMs that may be given what the operation brings in; any other
    # operation, any LLM.
    LLM_KINDS = %i[internal external].freeze
    LLMS = { internal_read: %i[internal] }.freeze

    DECLASSIFIED = { internal_read: :declassified_read }.freeze
    ENDORSED = { external_fetch: :endorsed_fetch, external_query: :endorsed_query }.freeze

    def self.declassify(op) = DECLASSIFIED.fetch(op, op)

    def self.endorse(op) = ENDORSED.fetch(op, op)

    # Why ops may not be done after history, on an LLM of this kind, or nil
    # when they may. The ops of one call are done together: they are
    # checked against the history only.
    def self.denial(history, ops, llm:)
      check!(ops)
      history.each do |done|
        clash = FORBIDS.fetch(done, []) & ops
        return "#{clash.join(", ")} cannot be done after #{done}, which this task has done" unless clash.empty?
      end
      ops.each do |op|
        kinds = LLMS[op] or next
        return "#{op} cannot be done here: what it brings may only be given to an #{kinds.join(" or ")} LLM, and this task runs on an #{llm} one" unless kinds.include?(llm)
      end
      nil
    end

    # Why a task with this history may not run on an LLM of this kind at
    # all (what it holds already may not be given to it), or nil.
    def self.llm_denial(history, llm:)
      op = check!(history).find { LLMS.key?(_1) && !LLMS[_1].include?(llm) } or return nil
      "this task holds what #{op} brings, which may only be given to an #{LLMS[op].join(" or ")} LLM, and its Mindset runs on an #{llm} one"
    end

    # The history with ops added, each once, in the order first done.
    def self.after(history, ops) = (history + check!(ops)).uniq

    def self.check!(ops)
      bad = ops - OPS
      raise ArgumentError, "unknown operations: #{bad.join(", ")}" unless bad.empty?
      ops
    end
  end
end
