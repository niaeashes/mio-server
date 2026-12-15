require "yaml"

module Mio
  # Practices: how a service is best set up, shipped with the server
  # (practices/*.md). Front matter: what it provides (for finding it from
  # a need), the toolset definition to propose as is, and the Mindsets
  # that should use it (with what to propose when one does not exist yet:
  # description, toolsets, prompt); the body is the guide for the family
  # (where to get a key, what goes out).
  #
  # A practice is followed as a walkthrough: its steps are worked out from
  # how things stand now (the toolset, its credential, the Mindsets), so
  # nothing about the progress is stored. Each step is done by the usual
  # proposal or form, so the family still approves everything.
  module Practices
    DIR = File.expand_path("../../practices", __dir__)
    MAX_FOUND = 5

    Practice = Data.define(:name, :title, :provides, :definition, :toolset, :mindsets, :guide)

    def self.load(path)
      meta, guide = Mindsets.read_file(path)
      name = File.basename(path, ".md")
      definition = meta["toolset"]
      toolset = definition && HTTPToolset.new(definition)
      raise HTTPToolset::Error, "#{path}: the toolset is named #{toolset.name}, not #{name}" if toolset && toolset.name != name
      mindsets = Array(meta["mindsets"]).map do |m|
        { "name" => m["name"].to_s, "add_toolsets" => Array(m["add_toolsets"]).map(&:to_s),
          "description" => m["description"]&.to_s, "toolsets" => Array(m["toolsets"]).map(&:to_s), "prompt" => m["prompt"]&.to_s&.strip }
      end
      Practice.new(name:, title: meta["title"].to_s, provides: Array(meta["provides"]).map(&:to_s), definition:, toolset:,
                   mindsets:, guide:)
    end

    def self.all(dir = DIR)
      return [] unless File.directory?(dir)
      Dir.children(dir).sort.filter_map { _1.end_with?(".md") && !_1.start_with?(".") ? load(File.join(dir, _1)) : nil }
    end

    def self.find(name, dir = DIR) = all(dir).find { _1.name == name }

    # Words that say nothing about a need.
    STOPWORDS = %w[the and for with that this want can could would please make able set use let get mio you our its
                   from into what how].freeze

    # From a need to the practices that meet it, best first: words of the
    # need that are words of a practice's name, title or provides, and
    # phrases of its provides found in the need (for text without spaces).
    def self.search(need, dir = DIR)
      text = need.to_s.downcase
      words = text.scan(/[a-z0-9]+/).reject { _1.length < 3 || STOPWORDS.include?(_1) }.uniq
      all(dir).filter_map do |p|
        hay = [p.name, p.title, *p.provides].join(" ").downcase.scan(/[a-z0-9]+/)
        score = words.count { hay.include?(_1) } + p.provides.count { text.include?(_1.downcase) }
        [p, score] if score.positive?
      end.sort_by { -_2 }.first(MAX_FOUND).map(&:first)
    end

    # The steps of a practice as things stand. state: done, waiting (for a
    # family member), next (Mio can do it now) or later (after an earlier
    # step).
    class Walkthrough
      Step = Data.define(:kind, :target, :state, :text)

      def initialize(practice, toolsets:, credentials:, mindsets:)
        @p = practice
        @toolsets = toolsets
        @credentials = credentials
        @mindsets = mindsets
      end

      attr_reader :practice

      def steps
        t = @p.toolset
        list = []
        active = t ? !@toolsets.active(t.name).nil? : true
        if t
          state = if active then :done
                  elsif proposed?(@toolsets, t.name) then :waiting
                  else :next
                  end
          list << Step.new(:toolset, t.name, state, "add the toolset #{t.name} (#{t.origin})")
        end
        if t&.slot
          status = @credentials&.list&.find { _1["name"] == t.slot.name }&.dig("status")
          state = if !active then :later
                  elsif status == "set" then :done
                  elsif status == "requested" then :waiting
                  else :next
                  end
          list << Step.new(:credential, t.slot.name, state, "enter the credential #{t.slot.name} (#{t.slot.purpose})")
        end
        @p.mindsets.each do |m|
          current = @mindsets.effective(m["name"])
          has = current && (m["add_toolsets"] - current.toolsets.map(&:name)).empty?
          state = if has then :done
                  elsif !active then :later
                  elsif proposed?(@mindsets, m["name"]) then :waiting
                  else :next
                  end
          list << Step.new(:mindset, m["name"], state, "let the mindset #{m["name"]} use #{m["add_toolsets"].join(", ")}")
        end
        list
      end

      def next_step = steps.find { _1.state == :next }

      def done? = steps.all? { _1.state == :done }

      def summary
        s = steps
        return "set up" if s.all? { _1.state == :done }
        "#{s.count { _1.state == :done }} of #{s.size} steps done"
      end

      private

      def proposed?(store, name)
        e = store.read("proposed", name)
        e && e["error"].nil?
      end
    end
  end
end
