module Mio
  # What a task holds, and what it may do next. A task has an Attribute
  # (tasks.attribute): the states it is in, each named after what put it
  # there. Every tool call declares the operations it does (Tool#ops); a
  # call is authorized only when no state of its task forbids one of them.
  # An authorized call moves the Attribute on (after); a call that is not
  # authorized is not run: why becomes its result. What was called with
  # what is in the records, not here. What a task holds also decides the
  # endpoints its inferences may run on (llm_kinds; LLMs chooses).
  #
  # Declassify's and Endorse's judgments of the whole task move it too,
  # when its job asks (declassify_task, endorse_task; Tasks.declassify,
  # Tasks.endorse): internal_read becomes declassified_read, external_*
  # becomes endorsed_*. A tool may put what it handles to the same
  # judgments to keep itself safe; that moves nothing. Every change is
  # appended to the audit with what caused it (Tasks.change_attribute).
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

    # The kinds of endpoint that may be given what a task in the state
    # holds; in any other, any.
    LLM_KINDS = %i[internal external].freeze
    LLMS = { internal_read: %i[internal] }.freeze

    # What the chat holds: the user's data, always.
    CHAT = %i[internal_read].freeze

    DECLASSIFIED = { internal_read: :declassified_read }.freeze
    ENDORSED = { external_fetch: :endorsed_fetch, external_query: :endorsed_query }.freeze

    # Why ops may not be done in the Attribute, or nil when they may. The
    # ops of one call are done together: they are checked against the
    # Attribute before them only.
    def self.denial(attr, ops)
      state = blocker(attr, ops) or return nil
      "#{(FORBIDS[state] & ops).join(", ")} cannot be done in #{state}, which this task is in"
    end

    # The state of the Attribute that forbids one of ops, or nil.
    def self.blocker(attr, ops)
      check!(ops)
      attr.find { FORBIDS.fetch(_1, []).intersect?(ops) }
    end

    # The kinds of endpoint that may be given what the Attribute holds.
    def self.llm_kinds(attr) = state(attr).reduce(LLM_KINDS) { |kinds, s| kinds & LLMS.fetch(s, LLM_KINDS) }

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
