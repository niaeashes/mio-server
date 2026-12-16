require "yaml"
require "fileutils"
require "time"

module Mio
  module Mindsets
    # Every Mindset but the built-in ones (chat, router), as Markdown files
    # in one directory (the original, like documents; read afresh every
    # time): <dir>/<name>.md. They are all alike: the user makes, changes
    # and removes them in the app, and every one that passes the checks is
    # a candidate when a job's Mindset is chosen (Router). The directory
    # starts with mindsets/defaults/*.md (assistant), copied once when it
    # does not exist yet.
    #
    # Front matter: description, tools (built-in ones, by name), toolsets
    # (the user's active HTTP and MCP toolsets, by name), llm,
    # max_tool_steps, timeout_seconds (and who made / last changed it,
    # when); the body is the prompt. A file that fails the checks is
    # listed with its error and never used.
    #
    # Its prompt goes to its llm with every job, so it is checked against
    # the private terms like a task's content. Its llm is one of mio.yml's
    # llms, which only the user writes; one whose tools may do what that
    # endpoint may never be given (Flow: reading the user's data needs one
    # marked data: private) is refused, as its job could never do it.
    class Store
      NAME = /\A[a-z][a-z0-9-]{1,39}\z/
      # The built-in ones, and the router's answer when none fits.
      RESERVED = [*BUILT_IN.map(&:name), "none"].freeze
      MAX_DESCRIPTION_CHARS = 200
      MAX_PROMPT_CHARS = 4000
      MAX_TOOL_STEPS = 20
      MAX_TIMEOUT_SECONDS = 3600
      # What a user gives (the app), besides the name.
      FIELDS = %w[description prompt tools toolsets llm max_tool_steps timeout_seconds].freeze
      META_KEYS = %w[description tools toolsets llm max_tool_steps timeout_seconds created_by created_at updated_by updated_at].freeze

      attr_reader :dir

      # llms: {name => "private" / "public"}, mio.yml's llms and their data
      # (a Mindset may name only those). default_llm: the one a Mindset
      # that names none runs on (agent.llm). rules: Privacy::Rules, for the
      # private terms (nil: not checked). toolsets: {name => Toolset}, the
      # user's it may name, or a callable giving them (approved later).
      def initialize(dir, llms:, default_llm: nil, rules: nil, clock: -> { Time.now }, toolsets: {})
        @dir = dir
        @llms = llms
        @default_llm = default_llm
        @toolsets = toolsets
        @rules = rules
        @clock = clock
      end

      # What a Mindset may name: built-in tools, the user's active toolsets
      # and llms.
      def tool_names = Mindsets.definable_tools

      def toolset_names = toolsets.keys

      def llm_names = @llms.keys

      # The first time only (no directory yet): the defaults. A default the
      # user removed later is not brought back.
      def seed(from = DEFAULTS_DIR)
        return false if File.directory?(@dir)
        FileUtils.mkdir_p(@dir)
        Dir.glob(File.join(from, "*.md")).each { FileUtils.cp(_1, @dir) } if File.directory?(from)
        true
      end

      # Every file, with what its tools may do (may) or why it cannot be
      # used (error). Without the prompt.
      def list = names.filter_map { entry(_1)&.except("prompt") }

      # One file, with its prompt; nil when there is none.
      def read(name) = entry(name)

      # Every Mindset that passes the checks: the candidates (Router).
      def all = names.filter_map { get(_1) }

      # The Mindset of this name, if it passes the checks; else nil.
      def get(name)
        meta, prompt = parse(name)
        meta && build(name, meta, prompt)
      rescue ArgumentError
        nil
      end

      # A new one. fields: FIELDS (string keys). Returns its entry; raises
      # ArgumentError when it would not pass or the name is taken.
      def create(name, fields, by: nil)
        name = name.to_s
        raise ArgumentError, "name: #{name} is taken" if path(name) && File.exist?(path(name))
        now = @clock.call.iso8601
        save(name, fields, "created_by" => by, "created_at" => now, "updated_by" => by, "updated_at" => now)
      end

      # Replaces what it is (every field; one not given is unset). Returns
      # its entry, or nil when there is none; raises ArgumentError when it
      # would not pass (the file is left as it was).
      def update(name, fields, by: nil)
        meta, = parse(name)
        return nil unless meta
        save(name, fields, meta.slice("created_by", "created_at").merge("updated_by" => by, "updated_at" => @clock.call.iso8601))
      end

      def remove(name)
        p = path(name) or return false
        return false unless File.file?(p) && !File.symlink?(p)
        File.delete(p)
        true
      end

      private

      def names
        return [] unless File.directory?(@dir)
        Dir.children(@dir).sort.filter_map { _1.end_with?(".md") && !_1.start_with?(".") ? _1.delete_suffix(".md") : nil }
      end

      def path(name)
        return nil unless name.is_a?(String) && NAME.match?(name)
        File.join(@dir, "#{name}.md")
      end

      # [meta, prompt], or nil when there is no such file.
      def parse(name)
        p = path(name) or return nil
        return nil if File.symlink?(p) || !File.file?(p)
        Mindsets.read_file(p)
      end

      # Checked first; written only when it passes.
      def save(name, fields, stamps)
        f = fields.to_h.transform_keys(&:to_s)
        unknown = f.keys - FIELDS - ["name"]
        raise ArgumentError, "unknown fields: #{unknown.join(", ")}" unless unknown.empty?
        meta = { "description" => f["description"].to_s.gsub(/\s+/, " ").strip, "tools" => f["tools"] || [],
                 "toolsets" => f["toolsets"] || [],
                 "llm" => blank(f["llm"]), "max_tool_steps" => f["max_tool_steps"], "timeout_seconds" => f["timeout_seconds"] }
               .merge(stamps).compact
        prompt = f["prompt"].to_s.strip
        build(name, meta, prompt)
        write(name, meta, prompt)
        entry(name)
      end

      def blank(v) = v.to_s.strip.empty? ? nil : v.to_s.strip

      def entry(name)
        meta, prompt = parse(name)
        return nil unless meta
        e = { "name" => name, "description" => meta["description"], "tools" => meta["tools"], "toolsets" => meta["toolsets"],
              "llm" => meta["llm"],
              "max_tool_steps" => meta["max_tool_steps"], "timeout_seconds" => meta["timeout_seconds"],
              "created_by" => meta["created_by"], "created_at" => meta["created_at"],
              "updated_by" => meta["updated_by"], "updated_at" => meta["updated_at"], "prompt" => prompt }
        m = build(name, meta, prompt)
        e.merge("may" => m.may.map(&:to_s), "error" => nil)
      rescue ArgumentError => err
        e.merge("may" => nil, "error" => err.message)
      end

      # The checks, in code: a Mindset, or ArgumentError saying why not.
      def build(name, meta, prompt)
        raise ArgumentError, "name: lowercase letters, digits and -, 2-40 characters, starting with a letter" unless NAME.match?(name)
        raise ArgumentError, "name: #{name} is built in" if RESERVED.include?(name)
        unknown = meta.keys - META_KEYS
        raise ArgumentError, "unknown keys: #{unknown.join(", ")}" unless unknown.empty?
        description = meta["description"].to_s
        raise ArgumentError, "description is empty" if description.strip.empty?
        raise ArgumentError, "description: at most #{MAX_DESCRIPTION_CHARS} characters" if description.length > MAX_DESCRIPTION_CHARS
        raise ArgumentError, "prompt is empty" if prompt.empty?
        raise ArgumentError, "prompt: at most #{MAX_PROMPT_CHARS} characters" if prompt.length > MAX_PROMPT_CHARS
        # Empty is allowed: a Mindset may need no tools.
        tools = names_in(meta, "tools", tool_names)
        available = toolsets
        sets = names_in(meta, "toolsets", available.keys)
        llm = meta["llm"]
        raise ArgumentError, "llm: #{llm} is not in mio.yml's llms" unless llm.nil? || @llms.key?(llm.to_s)
        steps = limit(meta, "max_tool_steps", MAX_TOOL_STEPS)
        timeout = limit(meta, "timeout_seconds", MAX_TIMEOUT_SECONDS)
        if @rules && (reason = (@rules.check({ "question" => prompt }) || @rules.check({ "question" => description })))
          raise ArgumentError, "it contains something that must not go outside (#{reason})"
        end
        m = Mindset.new(name:, prompt:, tools:, toolsets: sets.map { available.fetch(_1) }, llm: llm&.to_s,
                        max_tool_steps: steps, timeout_seconds: timeout, description:)
        runs_on = llm&.to_s || @default_llm
        kind = @llms[runs_on.to_s] == "private" ? :internal : :external
        if (op = m.may.find { Flow.denial([], [_1], llm: kind) })
          raise ArgumentError, "llm: its tools may do #{op}, which needs an endpoint marked data: private in mio.yml " \
                               "(#{@llms.select { _2 == "private" }.keys.join(", ").then { _1.empty? ? "none is" : _1 }})"
        end
        m
      end

      # The names meta[key] gives, each one of these.
      def names_in(meta, key, these)
        names = meta.fetch(key, [])
        raise ArgumentError, "#{key}: a list of names (#{these.join(", ")})" unless names.is_a?(Array)
        names = names.map(&:to_s).uniq
        bad = names - these
        raise ArgumentError, "#{key}: #{bad.join(", ")} cannot be used (only #{these.join(", ").then { _1.empty? ? "none" : _1 }})" unless bad.empty?
        names
      end

      def toolsets = @toolsets.respond_to?(:call) ? @toolsets.call : @toolsets

      def limit(meta, key, max)
        v = meta[key]
        return nil if v.nil?
        raise ArgumentError, "#{key}: a whole number from 1 to #{max}" unless v.is_a?(Integer) && v.between?(1, max)
        v
      end

      # To a temporary file first, then renamed (never read half-written).
      def write(name, meta, prompt)
        FileUtils.mkdir_p(@dir)
        tmp = File.join(@dir, ".#{name}.#{Process.pid}.#{Thread.current.object_id}.tmp")
        File.write(tmp, "#{YAML.dump(meta)}---\n#{prompt}\n")
        File.rename(tmp, path(name))
      ensure
        FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
      end
    end
  end
end
