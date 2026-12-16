require "yaml"
require "fileutils"
require "time"

module Mio
  class HTTPToolset
    # The user's HTTP and MCP toolsets (type: http, the default, or mcp:
    # MCPToolset), as definition files (YAML), read afresh every time:
    #   proposed/<name>.yml  written by propose; never used
    #   active/<name>.yml    approved by a user in the app, registered
    #                        (register: a recipe's, by the assistant), or
    #                        put there by hand
    # A file that fails the checks is listed with its error and never used.
    # Its tools may not share a name with a built-in tool or another active
    # toolset's.
    #
    # An active file also keeps how its last check went (Setup):
    # checked_at, and check_error when it failed. Saving it again clears
    # them: what was checked is not what is there now.
    class Store
      STATES = %w[proposed active].freeze
      META_KEYS = %w[proposed_by proposed_at approved_by approved_at checked_at check_error].freeze
      MAX_BYTES = 20_000

      # builtin_tools: tool names that are built in.
      def initialize(dir, builtin_tools:, clock: -> { Time.now })
        @dir = dir
        @builtin_tools = builtin_tools
        @clock = clock
      end

      def dir_for(state) = File.join(@dir, state)

      # text: the definition as YAML. Writes a proposal (replacing an
      # earlier one of the same name); returns its HTTPToolset or raises Error.
      def propose(text, proposed_by: nil)
        data = load(text).merge({ "proposed_by" => proposed_by, "proposed_at" => @clock.call.iso8601 }.compact)
        d = build(data)
        write("proposed", d.name, data)
        d
      end

      # text: the definition as YAML. Writes it to active/ (replacing one of
      # the same name), checked first, also against the other active
      # toolsets' tool names. Returns its HTTPToolset or raises Error.
      def register(text)
        data = load(text)
        d = build(data)
        clash = active_all.reject { _1.name == d.name }.flat_map { _1.tools.keys } & d.tools.keys
        raise Error, "tools already given by another toolset: #{clash.join(", ")}" unless clash.empty?
        write("active", d.name, data)
        d
      end

      # Every file in both states, with what follows from it or why it
      # cannot be used (error). Without the definition itself.
      def list
        STATES.flat_map do |state|
          d = dir_for(state)
          next [] unless File.directory?(d)
          Dir.children(d).sort.filter_map do |file|
            next unless file.end_with?(".yml") && !file.start_with?(".")
            entry(state, file.delete_suffix(".yml"))&.except("definition")
          end
        end
      end

      # One file, with its definition as YAML; nil when there is none.
      def read(state, name) = entry(state, name)

      # The active toolsets that pass the checks, in name order; one whose
      # tools a toolset before it already named is left out.
      def active_all
        taken = []
        names("active").filter_map do |name|
          d = active(name) or next
          next if d.tools.keys.intersect?(taken)
          taken.concat(d.tools.keys)
          d
        end
      end

      def active(name)
        data = parse("active", name) or return nil
        build(data)
      rescue Error
        nil
      end

      # Moves a proposal to active/, checked again first (also against the
      # other active toolsets' tool names). Returns the HTTPToolset.
      def approve(name, by:)
        data = parse("proposed", name) or raise Error, "no proposal named #{name}"
        d = build(data)
        clash = active_all.reject { _1.name == name }.flat_map { _1.tools.keys } & d.tools.keys
        raise Error, "tools already given by another toolset: #{clash.join(", ")}" unless clash.empty?
        write("active", name, data.merge("approved_by" => by, "approved_at" => @clock.call.iso8601))
        File.delete(path("proposed", name))
        d
      end

      # Lists an active MCP toolset's tools from its server and pins them in
      # its file (MCPToolset). credentials: a Credentials::Store, for one
      # that needs one. Returns the MCPToolset, or raises Error.
      def pin_tools(name, credentials: nil)
        data = parse("active", name) or raise Error, "no active toolset named #{name}"
        d = build(data)
        raise Error, "#{name} is not an MCP toolset" unless d.is_a?(MCPToolset)
        data = data.merge("tools" => MCPToolset.pinned(d.client(credentials: credentials).list_tools))
        d = build(data)
        clash = active_all.reject { _1.name == name }.flat_map { _1.tools.keys } & d.tools.keys
        raise Error, "tools already given by another toolset: #{clash.join(", ")}" unless clash.empty?
        write("active", name, data)
        d
      end

      # How its check went, kept in its active file: error nil when it
      # passed. False when there is no such file.
      def record_check(name, error)
        data = parse("active", name) or return false
        write("active", name, data.except("check_error").merge({ "checked_at" => @clock.call.iso8601, "check_error" => error }.compact))
        true
      end

      # How its last check went: {"checked_at", "check_error"}, or nil when
      # it was not checked since it was saved.
      def check_of(name)
        data = parse("active", name) or return nil
        data["checked_at"] ? data.slice("checked_at", "check_error") : nil
      end

      def remove(state, name)
        p = path(state, name) or return false
        return false unless File.file?(p) && !File.symlink?(p)
        File.delete(p)
        true
      end

      private

      # A definition as YAML: a mapping, without the metadata.
      def load(text)
        raise Error, "the definition is too long" if text.to_s.bytesize > MAX_BYTES
        data = (YAML.safe_load(text.to_s, aliases: false) rescue nil)
        raise Error, "the definition is not a YAML mapping" unless data.is_a?(Hash)
        data.except(*META_KEYS)
      end

      def path(state, name)
        return nil unless STATES.include?(state) && name.is_a?(String) && NAME.match?(name)
        File.join(dir_for(state), "#{name}.yml")
      end

      def names(state)
        d = dir_for(state)
        return [] unless File.directory?(d)
        Dir.children(d).sort.filter_map { _1.end_with?(".yml") && !_1.start_with?(".") ? _1.delete_suffix(".yml") : nil }
      end

      def parse(state, name)
        p = path(state, name) or return nil
        return nil if File.symlink?(p) || !File.file?(p)
        data = (YAML.safe_load(File.read(p, encoding: "UTF-8").scrub, aliases: false) rescue nil)
        data.is_a?(Hash) ? data : {}
      end

      def entry(state, name)
        data = parse(state, name) or return nil
        e = { "name" => name, "state" => state, "type" => data["type"] || "http", "description" => data["description"],
              "origin" => data["origin"] || Credentials.origin(data["url"]),
              "proposed_by" => data["proposed_by"], "proposed_at" => data["proposed_at"],
              "approved_by" => data["approved_by"], "approved_at" => data["approved_at"],
              "checked_at" => data["checked_at"], "check_error" => data["check_error"],
              "definition" => YAML.dump(data.except(*META_KEYS)) }
        raise Error, "the file is named #{name} but defines #{data["name"].inspect}" unless data["name"] == name
        d = build(data)
        e.merge("tools" => d.tools.keys, "credential" => d.slot&.name, "ops" => d.ops.map(&:to_s), "error" => nil)
      rescue Error => err
        e.merge("tools" => nil, "credential" => nil, "ops" => nil, "error" => err.message)
      end

      # type: http (the default) or mcp.
      def build(data)
        data = data.except(*META_KEYS)
        d = case data["type"]
            when nil, "http" then HTTPToolset.new(data.except("type"))
            when "mcp" then MCPToolset.new(data)
            else raise Error, "type: http or mcp"
            end
        clash = d.tools.keys & @builtin_tools
        raise Error, "tools: #{clash.join(", ")} are built in" unless clash.empty?
        d
      end

      # To a temporary file first, then renamed (never read half-written).
      def write(state, name, data)
        d = dir_for(state)
        FileUtils.mkdir_p(d)
        tmp = File.join(d, ".#{name}.#{Process.pid}.#{Thread.current.object_id}.tmp")
        File.write(tmp, YAML.dump(data))
        File.rename(tmp, path(state, name))
      ensure
        FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
      end
    end
  end
end
