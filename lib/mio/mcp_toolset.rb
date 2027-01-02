require "json"
require "uri"
require_relative "credentials"
require_relative "http_toolset"

module Mio
  # A remote MCP server (Streamable HTTP) made into a toolset by a
  # definition (type: mcp; a file in the user's toolsets, HTTPToolset::Store).
  #
  # Its tools are pinned in the file: listed from the server (tools/list)
  # when the toolset is tried without a tool (Tools#try_toolset:
  # Store#list_tools), and pinned once that listing is taken in
  # (Store#pin_tools); only those are offered and called. A server
  # that changes its tools later changes nothing here until they are
  # pinned again. The server's url, the credential's header and the ops
  # are the file's, as for an HTTP toolset; what comes back is always
  # untrusted, and so are the descriptions and parameter schemas pinned
  # from it: try_toolset lists both, whole, for Endorse to judge before
  # they are pinned.
  class MCPToolset
    class Error < HTTPToolset::Error; end

    PROTOCOL_VERSION = "2025-06-18"
    TOOL_NAME = /\A[A-Za-z0-9_-]{1,64}\z/
    MAX_TOOLS = 50
    MAX_DESCRIPTION_CHARS = 1000
    MAX_SCHEMA_CHARS = 4000
    MAX_RESPONSE_BYTES = 2_000_000
    MAX_RESULT_CHARS = 8000

    Tool = Data.define(:name, :description, :parameters)

    attr_reader :name, :description, :url, :origin, :slot, :ops, :tools

    def initialize(data, source: nil)
      where = source ? "#{source}: " : ""
      raise Error, "#{where}must be a mapping" unless data.is_a?(Hash)
      @name = HTTPToolset.name_of(data, where)
      @description = data["description"].to_s
      @url = data["url"].to_s
      @origin = Credentials.origin(@url)
      u = (URI.parse(@url) rescue nil)
      raise Error, "#{where}url: https://host[:port]/path, without a query" unless @origin && u && u.query.nil? && u.fragment.nil?
      @slot = HTTPToolset.slot_of(data, name: @name, origin: @origin, where: where)
      @ops = HTTPToolset.ops_of(data, where)
      list = data["tools"] || []
      raise Error, "#{where}tools: a list" unless list.is_a?(Array)
      @tools = list.map { tool(_1, where) }.to_h { [_1.name, _1] }
      raise Error, "#{where}tools: names must differ" unless @tools.size == list.size
    end

    # The tools as the file pins them, from what tools/list gave.
    def self.pinned(listed)
      raise Error, "the server gave more than #{MAX_TOOLS} tools" if listed.size > MAX_TOOLS
      listed.map do |t|
        t = {} unless t.is_a?(Hash)
        schema = t["inputSchema"].is_a?(Hash) ? t["inputSchema"] : { "type" => "object", "properties" => {} }
        # Not cut, as a description is: a cut schema is no schema.
        raise Error, "the server gave a tool's inputSchema over #{MAX_SCHEMA_CHARS} characters" if JSON.generate(schema).length > MAX_SCHEMA_CHARS
        { "name" => t["name"].to_s, "description" => t["description"].to_s.strip[0, MAX_DESCRIPTION_CHARS], "parameters" => schema }
      end
    end

    def client(credentials: nil) = Client.new(self, credentials: credentials)

    # What the model sees, as the other tool lists are written.
    def definitions
      @tools.values.map do |t|
        { type: "function", function: { name: t.name, description: t.description, parameters: t.parameters } }
      end
    end

    # As a Mindsets::Toolset.
    def toolset
      Mindsets::Toolset.new(name: @name, tools: @tools.keys, credentials: @slot ? [@slot.name] : [], definitions: definitions, ops: @ops)
    end

    # Talks to the server: one session (initialize, then the request) for
    # each call.
    class Client
      attr_reader :definition

      def initialize(definition, credentials: nil, timeout: 60)
        @d = @definition = definition
        @credentials = credentials
        @timeout = timeout
      end

      # What the server gives now: [{name, description, inputSchema}].
      def list_tools
        session do
          tools = []
          cursor = nil
          loop do
            r = rpc("tools/list", cursor ? { "cursor" => cursor } : {}, tool: "tools/list")
            tools.concat(Array(r["tools"]))
            cursor = r["nextCursor"]
            break if cursor.nil? || tools.size > MAX_TOOLS
          end
          tools
        end
      end

      # The text of what the tool gave, cut to MAX_RESULT_CHARS.
      def call(tool_name, args)
        t = @d.tools[tool_name] or raise Error, "#{@d.name} has no tool #{tool_name}"
        r = session { rpc("tools/call", { "name" => tool_name, "arguments" => checked_args(t, args) }, tool: tool_name) }
        text = Array(r["content"]).map { |c| c.is_a?(Hash) && c["type"] == "text" ? c["text"].to_s : "[#{c.is_a?(Hash) ? c["type"] : "?"}]" }
                                  .join("\n\n").strip
        raise Error, "#{@d.name} #{tool_name}: #{text.empty? ? "it failed" : text[0, 300]}" if r["isError"]
        text = "(nothing)" if text.empty?
        Tools.truncate(text, MAX_RESULT_CHARS)
      end

      private

      def session
        @session_id = nil
        @version = nil
        @next_id = 0
        init = rpc("initialize", { "protocolVersion" => PROTOCOL_VERSION, "capabilities" => {},
                                   "clientInfo" => { "name" => "mio", "version" => "1" } }, tool: "initialize")
        @version = init["protocolVersion"].to_s.then { _1.empty? ? PROTOCOL_VERSION : _1 }
        notify("notifications/initialized")
        yield
      end

      # A request; its result, or Error.
      def rpc(method, params, tool:)
        id = (@next_id += 1)
        res = post({ "jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params }, tool: tool)
        raise Error, "#{@d.name} #{method}: HTTP #{res.code}" unless (200..299).cover?(res.code)
        @session_id ||= res.headers["mcp-session-id"]
        msg = messages(res).find { _1["id"] == id } or raise Error, "#{@d.name} #{method}: no answer"
        if (err = msg["error"])
          raise Error, "#{@d.name} #{method}: #{err.is_a?(Hash) ? err["message"] : err}".slice(0, 300)
        end
        msg["result"].is_a?(Hash) ? msg["result"] : {}
      end

      def notify(method)
        res = post({ "jsonrpc" => "2.0", "method" => method }, tool: method)
        raise Error, "#{@d.name} #{method}: HTTP #{res.code}" unless (200..299).cover?(res.code)
      end

      def post(message, tool:)
        headers = { "Accept" => "application/json, text/event-stream" }
        headers["Mcp-Session-Id"] = @session_id if @session_id
        headers["MCP-Protocol-Version"] = @version if @version
        res = if (s = @d.slot)
                raise Error, "the #{s.name} credential is not set (ask the user for it with request_credential)" unless @credentials&.usable?(s.name)
                Credentials::HTTP.new(@credentials, toolset: @d.name)
                                 .exchange("POST", @d.url, json: message, headers: headers, credential: s.name, tool: tool, timeout: @timeout)
              else
                Credentials::HTTP.exchange("POST", @d.url, json: message, headers: headers, timeout: @timeout)
              end
        raise Error, "#{@d.name}: the reply is too large" if res.body.bytesize > MAX_RESPONSE_BYTES
        res
      rescue Credentials::Error, SystemCallError, IOError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError => e
        raise Error, "#{@d.name}: #{e.class}: #{e.message}"[0, 300]
      end

      # The JSON-RPC messages of a reply: JSON (one, or a batch), or an
      # event stream whose events carry them.
      def messages(res)
        list = if res.headers["content-type"].to_s.start_with?("text/event-stream")
                 res.body.split(/\r?\n\r?\n/).filter_map do |event|
                   data = event.lines.filter_map { |l| l.chomp.delete_prefix("data:").delete_prefix(" ") if l.start_with?("data:") }
                   data.empty? ? nil : (JSON.parse(data.join("\n")) rescue nil)
                 end
               else
                 parsed = JSON.parse(res.body)
                 parsed.is_a?(Array) ? parsed : [parsed]
               end
        list.flatten.select { _1.is_a?(Hash) }
      rescue JSON::ParserError
        raise Error, "#{@d.name}: the reply is not JSON"
      end

      # Only declared arguments; the required ones present. Their types are
      # the server's to check.
      def checked_args(t, args)
        args = {} unless args.is_a?(Hash)
        Array(t.parameters["required"]).each do |k|
          raise Error, "#{k} is required" if args[k].nil? || args[k].to_s.strip.empty?
        end
        props = t.parameters["properties"]
        props.is_a?(Hash) ? args.slice(*props.keys) : args
      end
    end

    private

    def tool(t, where)
      raise Error, "#{where}tools: each a mapping" unless t.is_a?(Hash)
      name = t["name"].to_s
      raise Error, "#{where}tools: #{name.inspect} is not a tool name" unless TOOL_NAME.match?(name)
      params = t["parameters"] || { "type" => "object", "properties" => {} }
      raise Error, "#{where}tools.#{name}.parameters: an object schema" unless params.is_a?(Hash) && params["type"] == "object"
      Tool.new(name:, description: t["description"].to_s[0, MAX_DESCRIPTION_CHARS], parameters: params)
    end
  end
end
