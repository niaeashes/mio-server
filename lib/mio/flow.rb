module Mio
  # What a task holds, and what it may do next. A task has an Attribute
  # (tasks.attribute): the states it is in, each named after what put it
  # there. Every tool call declares the operations it does (Tool#ops); a
  # call is authorized only when no state of its task forbids one of them
  # and the task's LLM may be given what the call brings in. An authorized
  # call moves the Attribute on (after); a call that is not authorized is
  # not run: why becomes its result. What was called with what is in the
  # records, not here.
  #
  # Declassify's and Endorse's judgments move the Attribute too: held data
  # becomes declassified (declassify), what came in from outside becomes
  # endorsed (endorse). Every change is appended to the audit with what
  # caused it (Tasks.change_attribute).
  module Flow
    OPS = %i[internal_read external_fetch external_query internal_write external_write meta_write].freeze

    STATES = %i[internal_read declassified_read external_fetch external_query endorsed_fetch endorsed_query].freeze

    NOTHING = [].freeze

    # In this state, none of these may be done. What was read may not go
    # out; once what was written outside came in, nothing is changed.
    FORBIDS = {
      internal_read: %i[external_query external_write],
      external_fetch: %i[external_write meta_write],
      external_query: %i[external_write meta_write],
    }.freeze

    # The LLMs that may be given what a task in the state holds; in any
    # other, any.
    LLM_KINDS = %i[internal external].freeze
    LLMS = { internal_read: %i[internal] }.freeze

    DECLASSIFIED = { internal_read: :declassified_read }.freeze
    ENDORSED = { external_fetch: :endorsed_fetch, external_query: :endorsed_query }.freeze

    # Why ops may not be done in the Attribute, on an LLM of this kind, or
    # nil when they may. The ops of one call are done together: they are
    # checked against the Attribute before them only.
    def self.denial(attr, ops, llm:)
      check!(ops)
      attr.each do |state|
        clash = FORBIDS.fetch(state, []) & ops
        return "#{clash.join(", ")} cannot be done in #{state}, which this task is in" unless clash.empty?
      end
      ops.each do |op|
        kinds = LLMS[op] or next
        return "#{op} cannot be done here: what it brings may only be given to an #{kinds.join(" or ")} LLM, and this task runs on an #{llm} one" unless kinds.include?(llm)
      end
      nil
    end

    # Why a task in the Attribute may not run on an LLM of this kind at all
    # (what it holds already may not be given to it), or nil.
    def self.llm_denial(attr, llm:)
      state = attr.find { LLMS.key?(_1) && !LLMS[_1].include?(llm) } or return nil
      "this task is in #{state}, whose data may only be given to an #{LLMS[state].join(" or ")} LLM, and its Mindset runs on an #{llm} one"
    end

    # The Attribute once ops are done.
    def self.after(attr, ops) = state(attr + (check!(ops) & STATES))

    # Declassify let what the task holds cross.
    def self.declassify(attr) = state(attr.map { DECLASSIFIED.fetch(_1, _1) })

    # Endorse let in what came from outside.
    def self.endorse(attr) = state(attr.map { ENDORSED.fetch(_1, _1) })

    # The states as kept: each once, in order.
    def self.state(list)
      bad = list - STATES
      raise ArgumentError, "unknown states: #{bad.join(", ")}" unless bad.empty?
      list.uniq.sort.freeze
    end

    def self.check!(ops)
      bad = ops - OPS
      raise ArgumentError, "unknown operations: #{bad.join(", ")}" unless bad.empty?
      ops
    end
  end
end
