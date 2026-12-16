require "yaml"
require "json"
require "uri"
require "net/http"
require_relative "credentials"

module Mio
  # An HTTP API made into a toolset by a definition (a file in the user's
  # toolsets, HTTPToolset::Store):
  # like an MCP server, a list of tools and a way to call one by name, but
  # every request is fixed by the file. The model gives only the arguments
  # its parameters declare; the method, the path and the origin are the
  # file's, and the credential (one per toolset, its slot named after it)
  # goes only in the header the file names (Credentials).
  #
  # The model's arguments are put in by whole-value placeholders only,
  # "{{args.<name>}}". No other templating, so a request has no shape the
  # file did not give it.
  #
  # Traits: its output is always untrusted (nothing shows who wrote what an
  # API returns). egress is external unless the file says internal: that
  # the origin is a place the user's data may go (their own mailbox,
  # say), a loosening the user grants by approving the file. Whether it
  # touches the user's data and what it changes are the file's too.
  class HTTPToolset
    class Error < StandardError; end

    METHODS = %w[GET POST PUT PATCH DELETE].freeze
    EFFECTS = %w[read write world].freeze
    EGRESS = %w[external internal].freeze
    NAME = /\A[a-z][a-z0-9-]{1,39}\z/
    TOOL_NAME = /\A[a-z][a-z0-9_]{1,63}\z/
    PLACEHOLDER = /\A\{\{args\.([a-z0-9_]+)\}\}\z/
    TYPES = { "string" => String, "integer" => Integer, "number" => Numeric, "boolean" => [TrueClass, FalseClass] }.freeze
    MAX_RESPONSE_BYTES = 2_000_000
    CUT = "\n…(rest omitted)"

    # What a field of the reply is, beyond its value: url (a page the job
    # may open next) or title (that page's title).
    KINDS = %w[url title].freeze

    Tool = Data.define(:name, :description, :parameters, :method, :path, :json, :query, :items, :fields) do
      def fields_of(kind) = fields.select { |_, spec| spec.is_a?(Hash) && spec["kind"] == kind }.keys
    end

    attr_reader :name, :description, :origin, :slot, :private_input, :effect, :egress, :tools

    def initialize(data, source: nil)
      where = source ? "#{source}: " : ""
      raise Error, "#{where}must be a mapping" unless data.is_a?(Hash)
      @name = self.class.name_of(data, where)
      @description = data["description"].to_s
      @origin = data["origin"].to_s
      raise Error, "#{where}origin: https://host[:port] only" unless Credentials.origin(@origin) == @origin
      @slot = self.class.slot_of(data, name: @name, origin: @origin, where: where)
      @private_input, @effect, @egress = self.class.traits_of(data, where)
      list = data["tools"]
      raise Error, "#{where}tools: a list" unless list.is_a?(Array) && !list.empty?
      @tools = list.map { tool(_1, where) }.to_h { [_1.name, _1] }
      raise Error, "#{where}tools: names must differ" unless @tools.size == list.size
    end

    # What an HTTP and an MCP toolset's file share.
    def self.name_of(data, where)
      name = data["name"].to_s
      raise Error, "#{where}name: lowercase letters, digits and -" unless NAME.match?(name)
      name
    end

    # [private_input, effect, egress]
    def self.traits_of(data, where)
      traits = data["traits"]
      raise Error, "#{where}traits: give private_input and effect" unless traits.is_a?(Hash)
      private_input = traits["private_input"]
      raise Error, "#{where}traits.private_input: true or false" unless [true, false].include?(private_input)
      effect = traits["effect"].to_s
      raise Error, "#{where}traits.effect: one of #{EFFECTS.join(", ")}" unless EFFECTS.include?(effect)
      egress = (traits["egress"] || "external").to_s
      raise Error, "#{where}traits.egress: one of #{EGRESS.join(", ")}" unless EGRESS.include?(egress)
      [private_input, effect, egress]
    end

    # Its credential's slot (named after the toolset), or nil.
    def self.slot_of(data, name:, origin:, where:)
      c = data["credential"] or return nil
      raise Error, "#{where}credential: a mapping" unless c.is_a?(Hash)
      Credentials::Slot.new(name: name, toolset: name, purpose: c["purpose"].to_s, origin: origin,
                            header: c.fetch("header", "Authorization").to_s, scheme: c.key?("scheme") ? c["scheme"] : "Bearer")
    rescue ArgumentError => e
      raise Error, "#{where}credential: #{e.message}"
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
      Mindsets::Toolset.new(name: @name, tools: @tools.keys, egress: @egress.to_sym, private_input: @private_input,
                            untrusted_output: true, effect: @effect.to_sym, credentials: @slot ? [@slot.name] : [],
                            definitions: definitions, ops: self.class.ops_of(@private_input, @effect, @egress))
    end

    # What a call of a tool with these traits does (Flow): it reads the
    # user's data when it touches it; it brings in what others wrote (an
    # API's output is untrusted), sending what the model wrote outside
    # unless its egress is internal (a mailbox: the user's data may go
    # there, yet its mail was written by others); it changes something
    # here (write) or acts outside (world).
    def self.ops_of(private_input, effect, egress)
      ops = []
      ops << :internal_read if private_input
      ops << (egress.to_s == "external" ? :external_query : :external_fetch)
      ops << :internal_write if effect.to_s == "write"
      ops << :external_write if effect.to_s == "world"
      ops
    end

    # Calls one tool. credentials: a Credentials::Store, for a toolset
    # that needs one.
    class Client
      attr_reader :definition

      def initialize(definition, credentials: nil, timeout: 60)
        @d = @definition = definition
        @credentials = credentials
        @timeout = timeout
      end

      # => [{field => value}] as the tool's response section says.
      def call(tool_name, args)
        t = @d.tools[tool_name] or raise Error, "#{@d.name} has no tool #{tool_name}"
        args = checked_args(t, args)
        url = @d.origin + t.path
        query = t.query && resolve(t.query, args)
        url += "?#{URI.encode_www_form(query)}" if query && !query.empty?
        json = t.json && resolve(t.json, args)
        code, body = send_request(t, url, json)
        raise Error, "#{@d.name} #{tool_name}: HTTP #{code}" unless (200..299).cover?(code)
        raise Error, "#{@d.name} #{tool_name}: the reply is too large" if body.bytesize > MAX_RESPONSE_BYTES
        extract(t, JSON.parse(body))
      rescue JSON::ParserError
        raise Error, "#{@d.name} #{tool_name}: the reply is not JSON"
      end

      private

      def send_request(t, url, json)
        s = @d.slot or return Credentials::HTTP.plain(t.method, url, json: json, timeout: @timeout)
        raise Error, "the #{s.name} credential is not set (ask the user for it with request_credential)" unless @credentials&.usable?(s.name)
        Credentials::HTTP.new(@credentials, toolset: @d.name)
                         .request(t.method, url, json: json, credential: s.name, tool: t.name, timeout: @timeout)
      end

      # Only declared arguments, of the declared types; the required ones present.
      def checked_args(t, args)
        args = {} unless args.is_a?(Hash)
        props = t.parameters["properties"] || {}
        Array(t.parameters["required"]).each do |k|
          raise Error, "#{k} is required" if args[k].nil? || args[k].to_s.strip.empty?
        end
        props.each_with_object({}) do |(k, spec), out|
          next if args[k].nil?
          type = TYPES[spec["type"]]
          raise Error, "#{k} must be a #{spec["type"]}" if type && Array(type).none? { args[k].is_a?(_1) }
          out[k] = args[k]
        end
      end

      # Placeholders become their values; a value that is not there leaves
      # its key out.
      def resolve(value, args)
        case value
        when Hash then value.each_with_object({}) { |(k, v), h| r = resolve(v, args); h[k] = r unless r.nil? }
        when Array then value.map { resolve(_1, args) }.compact
        when String
          m = value.match(PLACEHOLDER) or return value
          args[m[1]]
        else value
        end
      end

      # items: a list of objects, or an object of lists of one length (one
      # row per index, as weather APIs give days).
      def extract(t, data)
        list = t.items ? dig(data, t.items) : [data]
        list = rows(list) if list.is_a?(Hash)
        raise Error, "#{@d.name} #{t.name}: #{t.items} is not a list" unless list.is_a?(Array)
        list.select { _1.is_a?(Hash) }.map do |item|
          t.fields.to_h do |field, spec|
            from, max = spec.is_a?(Hash) ? [spec["from"], spec["max_chars"]] : [spec, nil]
            v = dig(item, from)
            v = v.to_s.gsub(/\s+/, " ").strip if v.is_a?(String) || max
            v = "#{v[0, max]}#{CUT}" if max.is_a?(Integer) && v.length > max
            [field, v]
          end
        end
      end

      def dig(data, path) = path.to_s.split(".").reduce(data) { |d, k| d.is_a?(Hash) ? d[k] : nil }

      def rows(columns)
        lengths = columns.values.map { _1.is_a?(Array) ? _1.length : -1 }.uniq
        return nil unless lengths.size == 1 && lengths.first >= 0
        Array.new(lengths.first) { |i| columns.transform_values { _1[i] } }
      end
    end

    private

    def tool(t, where)
      raise Error, "#{where}tools: each a mapping" unless t.is_a?(Hash)
      name = t["name"].to_s
      raise Error, "#{where}tools: #{name.inspect} is not a tool name" unless TOOL_NAME.match?(name)
      at = "#{where}tools.#{name}"
      params = t["parameters"] || { "type" => "object", "properties" => {} }
      raise Error, "#{at}.parameters: an object schema" unless params.is_a?(Hash) && params["type"] == "object"
      req = t["request"]
      raise Error, "#{at}.request: a mapping" unless req.is_a?(Hash)
      method = req["method"].to_s.upcase
      raise Error, "#{at}.request.method: one of #{METHODS.join(", ")}" unless METHODS.include?(method)
      path = req["path"].to_s
      raise Error, "#{at}.request.path: starts with / and has no query" unless path.start_with?("/") && !path.match?(/[?#\s]|\/\//)
      res = t["response"]
      raise Error, "#{at}.response.fields: a mapping" unless res.is_a?(Hash) && res["fields"].is_a?(Hash)
      res["fields"].each do |f, spec|
        next if spec.is_a?(String)
        unless spec.is_a?(Hash) && spec["from"].is_a?(String) && (spec["kind"].nil? || KINDS.include?(spec["kind"])) &&
               (spec["max_chars"].nil? || (spec["max_chars"].is_a?(Integer) && spec["max_chars"].positive?))
          raise Error, "#{at}.response.fields.#{f}: a key, or {from, max_chars (a number), kind: #{KINDS.join(" / ")}}"
        end
      end
      Tool.new(name:, description: t["description"].to_s, parameters: params, method:, path:, json: req["json"],
               query: req["query"], items: res["items"], fields: res["fields"])
    end
  end
end
