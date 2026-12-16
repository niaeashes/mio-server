require_relative "flow"

module Mio
  # One built-in tool: what the model is shown of it (definition), what the
  # app says while it runs (status), what it does (handler), and the
  # operations it does (Flow): may, every one it can do; ops, the ones a
  # call does, as a list or worked out from the call's arguments. Every
  # built-in tool is made with Tool.define, next to the code it runs
  # (lib/mio/tools/, WebTools), so one place says all there is to know
  # about it. The tools of the user's HTTP and MCP toolsets are not these.
  #
  # handler: a block run on the Tools with (args, context); nil for a tool
  # another runs (web_fetch: WebTools). chat_only: it means something only
  # in the user's chat, so no Mindset file may name it.
  #
  # What a tool returns follows docs/writing-guide.md: what happened, for
  # the model, then what to tell the users of it and what not
  # (Tools::FOR_USERS, Tools::IN_ANSWER).
  Tool = Data.define(:name, :description, :parameters, :status, :handler, :may, :ops, :chat_only) do
    # What the model is shown of it.
    def definition = { type: "function", function: { name:, description:, parameters: } }

    # The operations a call with these arguments does. context: what the
    # call is made in (given: the URLs the user gave the task).
    def ops_for(args, context = {})
      list = ops.respond_to?(:call) ? ops.call(args || {}, context) : ops
      extra = list - may
      raise ArgumentError, "tool #{name}: #{extra.join(", ")} is not among what it may do" unless extra.empty?
      list
    end
  end

  class Tool
    NO_PARAMETERS = { type: "object", properties: {} }.freeze

    @all = []

    class << self
      # Registers a built-in tool; they are sent in the order they are
      # defined. ops: a list, or a callable taking the call's arguments and
      # context (then may lists every operation it can give).
      def define(name, status:, description:, parameters: NO_PARAMETERS, ops: [], may: nil, chat_only: false, &handler)
        raise ArgumentError, "tool #{name} is defined twice" if find(name)
        may ||= ops.respond_to?(:call) ? (raise ArgumentError, "tool #{name}: may is required with ops worked out per call") : ops
        Flow.check!(may)
        @all << new(name:, description:, parameters:, status:, handler:, may: may.freeze, ops: ops.respond_to?(:call) ? ops : ops.freeze,
                    chat_only:)
      end

      # Every built-in tool, in the order they are sent.
      def all = @all.dup

      def find(name) = @all.find { _1.name == name }

      def names = @all.map(&:name)
    end
  end
end
