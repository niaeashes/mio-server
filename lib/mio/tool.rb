module Mio
  # One built-in tool: what the model is shown of it (definition), what the
  # app says while it runs (status), and what it does (handler). Every
  # built-in tool is made with Tool.define, next to the code it runs
  # (lib/mio/tools/, WebTools), so one place says all there is to know
  # about it. The tools of the user's HTTP and MCP toolsets are not these.
  #
  # handler: a block run on the Tools with (args, context); nil for a tool
  # another runs (web_fetch: WebTools).
  Tool = Data.define(:name, :description, :parameters, :status, :handler) do
    # What the model is shown of it.
    def definition = { type: "function", function: { name:, description:, parameters: } }
  end

  class Tool
    NO_PARAMETERS = { type: "object", properties: {} }.freeze

    @all = []

    class << self
      # Registers a built-in tool; they are sent in the order they are
      # defined.
      def define(name, status:, description:, parameters: NO_PARAMETERS, &handler)
        raise ArgumentError, "tool #{name} is defined twice" if find(name)
        @all << new(name:, description:, parameters:, status:, handler:)
      end

      # Every built-in tool, in the order they are sent.
      def all = @all.dup

      def find(name) = @all.find { _1.name == name }

      def names = @all.map(&:name)
    end
  end
end
