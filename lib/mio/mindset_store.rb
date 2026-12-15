require "yaml"
require "fileutils"
require "time"

module Mio
  module Mindsets
    # Mindsets defined beside the built-in ones, as Markdown files (the
    # original, like documents; read afresh every time):
    #   proposed/<name>.md  written by propose_mindset; never used
    #   active/<name>.md    approved by a family member in the app (or put
    #                       there by hand)
    # Front matter: description, toolsets, llm, max_tool_steps,
    # timeout_seconds (and who proposed / approved it, when); the body is
    # the prompt. A file that fails the checks is listed with its error and
    # never used. Only the family moves a file to active/: Mio proposes.
    #
    # A defined Mindset runs outside, as a task (Research): its toolsets are
    # those in DEFINABLE, and its prompt goes outside with it, so it is
    # checked against the private terms like a task's content.
    #
    # Its llm is one of mio.yml's llms, which only the family writes; the
    # endpoint sees the whole context, so one that touches the family's data
    # must name an endpoint marked data: private there.
    class Store
      STATES = %w[proposed active].freeze
      NAME = /\A[a-z][a-z0-9-]{1,39}\z/
      # Built-in names a file may not take; a preset's (research, router)
      # it may, to replace that preset. Old jobs name chat / report /
      # heartbeat as theirs: kept off too.
      RESERVED = (BUILT_IN.map(&:name) - PRESETS.keys + %w[chat report heartbeat diagnostician]).freeze
      MAX_DESCRIPTION_CHARS = 200
      MAX_PROMPT_CHARS = 4000
      MAX_TOOL_STEPS = 20
      MAX_TIMEOUT_SECONDS = 3600
      META_KEYS = %w[description toolsets llm max_tool_steps timeout_seconds proposed_by proposed_at approved_by approved_at].freeze

      attr_reader :dir

      # llms: {name => "private" / "public"}, mio.yml's llms and their data
      # (a Mindset may name only those). rules: Privacy::Rules, for the
      # private terms (nil: not checked). definable: {name => Toolset} it
      # may be made of, or a callable giving it (toolsets approved later).
      def initialize(dir, llms:, rules: nil, clock: -> { Time.now }, definable: DEFINABLE)
        @dir = dir
        @llms = llms
        @definable = definable
        @rules = rules
        @clock = clock
      end

      def dir_for(state) = File.join(@dir, state)

      # Writes a proposal (replacing an earlier proposal of the same name)
      # and returns its Mindset; raises ArgumentError when it would not pass.
      def propose(name:, description:, prompt:, toolsets: nil, llm: nil, max_tool_steps: nil, timeout_seconds: nil, proposed_by: nil)
        meta = { "description" => description.to_s.gsub(/\s+/, " ").strip, "toolsets" => toolsets || Mindsets::DEFINABLE.keys,
                 "llm" => llm, "max_tool_steps" => max_tool_steps, "timeout_seconds" => timeout_seconds,
                 "proposed_by" => proposed_by, "proposed_at" => @clock.call.iso8601 }.compact
        prompt = prompt.to_s.strip
        mindset = build(name.to_s, meta, prompt)
        write("proposed", name, meta, prompt)
        mindset
      end

      # Every file in both states, with what follows from it (side, traits)
      # or why it cannot be used (error). Without the prompt.
      def list
        STATES.flat_map do |state|
          d = dir_for(state)
          next [] unless File.directory?(d)
          Dir.children(d).sort.filter_map do |file|
            next unless file.end_with?(".md") && !file.start_with?(".")
            entry(state, file.delete_suffix(".md"))&.except("prompt")
          end
        end
      end

      # One file, with its prompt; nil when there is none.
      def read(state, name)
        entry(state, name)
      end

      # Every active Mindset that passes the checks.
      def active_all
        d = dir_for("active")
        return [] unless File.directory?(d)
        Dir.children(d).sort.filter_map { _1.end_with?(".md") && !_1.start_with?(".") && active(_1.delete_suffix(".md")) }
      end

      # The Mindset that runs under this name: the family's active one, else
      # the preset of that name (also when the family's fails the checks), or nil.
      def effective(name) = active(name) || PRESETS[name]

      # An active Mindset that passes the checks, or nil.
      def active(name)
        meta, prompt = parse("active", name)
        meta && build(name, meta, prompt)
      rescue ArgumentError
        nil
      end

      # Moves a proposal to active/ (replacing the active one of that name),
      # checked again first. Returns the Mindset; raises ArgumentError.
      def approve(name, by:)
        meta, prompt = parse("proposed", name)
        raise ArgumentError, "no proposal named #{name}" unless meta
        mindset = build(name, meta, prompt)
        meta = meta.merge("approved_by" => by, "approved_at" => @clock.call.iso8601)
        write("active", name, meta, prompt)
        File.delete(path("proposed", name))
        mindset
      end

      # Deletes a proposal (declined) or an active Mindset (retired).
      def remove(state, name)
        p = path(state, name) or return false
        return false unless File.file?(p) && !File.symlink?(p)
        File.delete(p)
        true
      end

      private

      def path(state, name)
        return nil unless STATES.include?(state) && name.is_a?(String) && NAME.match?(name)
        File.join(dir_for(state), "#{name}.md")
      end

      # [meta, prompt], or nil when there is no such file.
      def parse(state, name)
        p = path(state, name) or return nil
        return nil if File.symlink?(p) || !File.file?(p)
        Mindsets.read_file(p)
      end

      def entry(state, name)
        meta, prompt = parse(state, name)
        return nil unless meta
        e = { "name" => name, "state" => state, "description" => meta["description"], "toolsets" => meta["toolsets"],
              "llm" => meta["llm"], "max_tool_steps" => meta["max_tool_steps"], "timeout_seconds" => meta["timeout_seconds"],
              "proposed_by" => meta["proposed_by"], "proposed_at" => meta["proposed_at"],
              "approved_by" => meta["approved_by"], "approved_at" => meta["approved_at"], "prompt" => prompt }
        m = build(name, meta, prompt)
        e.merge("side" => m.side, "traits" => m.traits, "error" => nil)
      rescue ArgumentError => err
        e.merge("side" => nil, "traits" => nil, "error" => err.message)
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
        names = meta["toolsets"]
        definable = @definable.respond_to?(:call) ? @definable.call : @definable
        # Empty is allowed: a Mindset may need no tools (the router).
        raise ArgumentError, "toolsets: a list of names (#{definable.keys.join(", ")})" unless names.is_a?(Array)
        bad = names.map(&:to_s) - definable.keys
        raise ArgumentError, "toolsets: #{bad.join(", ")} cannot be used (only #{definable.keys.join(", ")})" unless bad.empty?
        llm = meta["llm"]
        raise ArgumentError, "llm: #{llm} is not in mio.yml's llms" unless llm.nil? || @llms.key?(llm.to_s)
        steps = limit(meta, "max_tool_steps", MAX_TOOL_STEPS)
        timeout = limit(meta, "timeout_seconds", MAX_TIMEOUT_SECONDS)
        if @rules && (reason = @rules.check({ "question" => prompt, "queries" => [description] }))
          raise ArgumentError, "it contains something that must not go outside (#{reason})"
        end
        m = Mindset.new(name:, prompt:, toolsets: names.uniq.map { definable.fetch(_1.to_s) }, llm: llm&.to_s,
                        max_tool_steps: steps, timeout_seconds: timeout, description:)
        if (preset = PRESETS[name]) && m.side != preset.side
          raise ArgumentError, "it replaces the preset #{name}, which runs #{preset.side}; so must it"
        end
        if m.private_input? && @llms[llm.to_s] != "private"
          raise ArgumentError, "llm: it touches the family's data, so it needs an endpoint marked data: private in mio.yml " \
                               "(#{@llms.select { _2 == "private" }.keys.join(", ").then { _1.empty? ? "none is" : _1 }})"
        end
        m
      end

      def limit(meta, key, max)
        v = meta[key]
        return nil if v.nil?
        raise ArgumentError, "#{key}: a whole number from 1 to #{max}" unless v.is_a?(Integer) && v.between?(1, max)
        v
      end

      # To a temporary file first, then renamed (never read half-written).
      def write(state, name, meta, prompt)
        d = dir_for(state)
        FileUtils.mkdir_p(d)
        tmp = File.join(d, ".#{name}.#{Process.pid}.#{Thread.current.object_id}.tmp")
        File.write(tmp, "#{YAML.dump(meta)}---\n#{prompt}\n")
        File.rename(tmp, path(state, name))
      ensure
        FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
      end
    end
  end
end
