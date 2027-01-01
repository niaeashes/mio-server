require_relative "id"
require_relative "flow"
require_relative "openai_compatible"

module Mio
  # One built-in tool: what the model is shown of it (definition), what the
  # app says while it runs (status), what it does (handler), and the
  # operations it does (Flow): may, every one it can do; ops, the ones a
  # call does, as a list or worked out from the call's arguments. Every
  # built-in tool is made with Tool.define, next to the code it runs
  # (lib/mio/tools/), so one place says all there is to know about it.
  # The tools of the user's HTTP and MCP toolsets are Tools too, made for
  # each toolset (Tool.build, Tools.toolset_tool) from what its file says,
  # and run and resumed by the Tools as the built-in ones are.
  #
  # prepare: a callable run on a call's arguments with (args, context)
  # after the model answers and before the call is recorded (Agent#step);
  # what it returns is recorded and run: a Hash, the arguments; a String,
  # an error, which is recorded as the call's result instead of running it.
  # It tidies the arguments, checks their form, and writes in what the tool
  # gives the call itself (a field not in parameters: it overwrites what the
  # model may have put there). It does nothing outside and ends at once (the
  # worker waits on it; what it did would not be recorded if the process
  # died before the call is). Whether a task may do what the call does is
  # not for it: that is decided just before the call runs (Agent#authorize).
  # nil: the arguments as the model gave them, as for the user's HTTP and
  # MCP toolsets' tools.
  #
  # handler: a block run on the Tools with (args, context). chat_only: it
  # means something only in the user's chat, so no Mindset file may name
  # it.
  #
  # resume: what a call of it that has no result comes to when its job
  # runs again (Agent): a callable run on the Tools with (args, context)
  # (Tools#resume), giving its result, AWAIT (it still waits: for the
  # users, say), or nil: it will not go on, so it was cut off where it ran
  # (a crash) and is told so, not run again. nil (the default): every such
  # call is one cut off. Whether a call waits is its tool's to say alone,
  # from what it kept in the call's memo (Tools#memo) as it ran.
  #
  # request: what a call of it that waits asks the users for, as their app
  # is to show it: a callable run on the Tools with (args, context)
  # (Tools#request), giving a Hash with its kind ("kind": what it asks for,
  # so the app can draw each kind its own way) and what the app needs to
  # show it, or nil: it asks nothing now (not yet, or no more). It reads
  # the call's arguments and memo only, and changes nothing. It is how the
  # users are shown what the chat's model must not read (what a task
  # found, what would go outside, text from outside): a tool that asks
  # for such a thing keeps it in the memo before it waits, and tells the
  # chat (an event) only that its call asks, and what kind of thing; the
  # app reads the rest by the call's id (GET /api/requests/<id>). Which
  # call asks what is the tool's alone: the server only finds the call
  # and its tool by name. nil (the default): its calls ask nothing.
  #
  # What a tool returns follows docs/writing-guide.md: what happened, for
  # the model, then what to tell the users of it and what not
  # (Tools::FOR_USERS, Tools::IN_ANSWER).
  Tool = Data.define(:name, :description, :parameters, :status, :handler, :may, :ops, :chat_only, :prepare, :resume, :request) do
    # What the model is shown of it.
    def definition = { type: "function", function: { name:, description:, parameters: } }

    # The arguments a call is recorded and run with (a Hash), or an error
    # (a String). context: the call's (mindset, task_id, session). A prepare
    # that fails, or gives neither, is that call's error: the other calls
    # of the same answer are still recorded and run.
    def prepare_call(args, context = {})
      return args unless prepare
      out = prepare.call(args, context)
      return out if out.is_a?(Hash) || out.is_a?(String)
      raise TypeError, "prepare gave #{out.class}, not the arguments or an error"
    rescue StandardError => e
      "Error: #{name} could not take this call (#{e.class}: #{e.message})"
    end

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

    # The id a call is given by whoever runs it (Agent, Router), in place of
    # any the model gave: one of Mio's (ID), so whatever a call leaves
    # behind (its result, its memo, an event it posted) is found by it
    # alone. A model's ids may repeat (call_0 in every answer).
    def self.call_id = ID.new

    @all = []

    class << self
      # Registers a built-in tool (build); they are sent in the order they
      # are defined.
      def define(name, **fields, &handler)
        raise ArgumentError, "tool #{name} is defined twice" if find(name)
        @all << build(name, **fields, &handler)
      end

      # A tool, not registered: a built-in one (define), or one of a
      # toolset's (Tools.toolset_tool). ops: a list, or a callable taking
      # the call's arguments and context (then may lists every operation it
      # can give).
      def build(name, status:, description:, parameters: NO_PARAMETERS, ops: [], may: nil, chat_only: false, prepare: nil, resume: nil,
                request: nil, &handler)
        may ||= ops.respond_to?(:call) ? (raise ArgumentError, "tool #{name}: may is required with ops worked out per call") : ops
        Flow.check!(may)
        new(name:, description:, parameters:, status:, handler:, may: may.freeze, ops: ops.respond_to?(:call) ? ops : ops.freeze,
            chat_only:, prepare:, resume:, request:)
      end

      # Every built-in tool, in the order they are sent.
      def all = @all.dup

      def find(name) = @all.find { _1.name == name }

      # A model's call as every runner of calls (Agent, Router) takes it:
      # an id of Mio's (call_id), and its arguments a Hash. Arguments that
      # are no JSON object are kept as the model sent them (raw_arguments,
      # OpenAICompatible.read_arguments), with {} as the Hash.
      def normalize(call)
        fn = call["function"] || {}
        args, raw = OpenAICompatible.read_arguments(fn["arguments"])
        { "id" => call_id, "function" => { "name" => fn["name"].to_s, "arguments" => args,
                                           "raw_arguments" => fn["raw_arguments"] || raw }.compact }
      end

      # A call (normalized: arguments a Hash) as its tool prepares it
      # (Tool#prepare_call), for any runner of calls (Agent, Router):
      # [the call, the error prepare gave (nil: none)]. A call whose
      # arguments were no JSON object is not prepared nor run: that is its
      # error. A tool the Mindset does not have, or one without prepare
      # (the user's toolsets'), keeps the arguments as they came.
      def prepare(call, mindset:, **context)
        fn = call["function"]
        if fn["raw_arguments"]
          return [call, "Error: the arguments were not a JSON object, so #{fn["name"]} was not called. " \
                        "Call it again with its arguments as one JSON object."]
        end
        tool = mindset.tool(fn["name"])
        return [call, nil] unless tool
        out = tool.prepare_call(fn["arguments"], { mindset:, **context })
        return [call, out] if out.is_a?(String)
        [call.merge("function" => fn.merge("arguments" => out)), nil]
      end

      def names = @all.map(&:name)
    end
  end
end
