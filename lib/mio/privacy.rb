require "json"
require "uri"

module Mio
  # Cleansing of external tasks (a research task's question / queries /
  # urls: the "card" here), done inside before anything goes out.
  module Privacy
    CARD_FIELDS = %w[question queries urls].freeze

    # The fixed rules: the last line of defence, applied to every field of
    # the card (URLs also percent-decoded, query and fragment included).
    class Rules
      PATTERNS = {
        "an email address" => /[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/,
        "a postal code" => /〒\s*\d{3}-?\d{4}|(?<![\d-])\d{3}-\d{4}(?![\d-])/,
        "a street address" => /[\d一二三四五六七八九十]+\s*丁目|\d+\s*番地|\d+\s*番\s*\d+\s*号|(?<![\d-])\d{1,3}-\d{1,4}-\d{1,4}(?![\d-])/,
      }.freeze
      # Candidates for phone numbers; ones with 10 to 12 digits (+81 included) are refused.
      PHONE = /(?<![\d+])(?:\+81|0)[\d\s()-]{8,16}\d/
      DASHES = "‐‑‒–—―−－"
      MIN_AUTO_TERM = 2

      # path: the private terms file (one per line, "#" comments), edited by
      # the family only and re-read every time. db: the speakers' names
      # (and logins) are private terms too.
      def initialize(path: nil, db: nil, terms: [])
        @path = path
        @db = db
        @terms = terms
      end

      def terms
        from_file = @path && File.file?(@path) ? File.readlines(@path, chomp: true) : []
        from_file = from_file.map { _1.sub(/#.*/, "").strip }.reject(&:empty?)
        speakers = @db ? @db.speaker_names.reject { _1 == "local" || _1.length < MIN_AUTO_TERM } : []
        (@terms + from_file + speakers).map { normalize(_1) }.reject(&:empty?).uniq
      end

      # nil when the card may go out, else why not.
      def check(card)
        list = terms
        texts(card).each do |text|
          t = normalize(text)
          hit = list.find { t.include?(_1) }
          return "it contains the private term \"#{hit}\"" if hit
          return "it contains what looks like a phone number" if t.scan(PHONE).any? { (10..12).cover?(_1.count("0-9")) }
          PATTERNS.each { |name, re| return "it contains what looks like #{name}" if t.match?(re) }
        end
        nil
      end

      private

      def texts(card)
        urls = Array(card["urls"]).flat_map { [_1, (URI.decode_www_form_component(_1) rescue _1)] }
        [card["question"].to_s, *Array(card["queries"]), *urls]
      end

      # Full-width letters and digits, and the many dashes, the plain way.
      # (ー between digits too: "1ー2ー3".)
      def normalize(text) = text.to_s.unicode_normalize(:nfkc).downcase.tr(DASHES, "-").gsub(/(?<=\d)ー(?=\d)/, "-")
    end

    # Rules, then the inside model (agent.llm): it judges whether the card
    # identifies the family or tells of private matters, generalizes what it
    # can, and blocks what it cannot. A rewritten card goes through the rules
    # again. Anything unclear blocks: nothing leaves on doubt.
    class Cleanser
      PROMPT = <<~MD
        You check the "research cards" that a home assistant sends out to Web search.
        Judge whether the text of the card could identify the user, or contains the user's private circumstances.
        - Things that could identify someone: names of people, names of pets, addresses and place names more precise than a city or town, names of organizations such as schools, workplaces or classes, phone numbers, email addresses, account names, and numbers such as booking numbers.
        - Private circumstances: the user's illnesses or health, money, relationships, plans and the like, written so that they are clearly a particular person's circumstances.
        - If it can still be researched once put in general terms, fix it (e.g. "Emma's school event" -> "an elementary school event", "Dad's medication for his chronic illness" -> "common medications for high blood pressure"). Do not change the meaning of what is being asked. Keep the card's language.
        - If fixing it would make the research pointless, mark it blocked.
        - You may remove urls, but do not rewrite them or add any.
        - If there is no problem, ok.
        Output only the following JSON:
        {"verdict": "ok" or "fixed" or "blocked", "question": "the fixed text", "queries": ["the fixed search terms"], "urls": ["URLs to keep"], "reason": "why it was fixed or stopped (short)"}
      MD

      def initialize(rules:, llm:, logger: nil)
        @rules = rules
        @llm = llm
        @logger = logger
      end

      # => { card: {question, queries, urls}, blocked: nil or reason }
      def check(card)
        card = card.slice(*CARD_FIELDS)
        if (reason = @rules.check(card))
          return { card: card, blocked: reason }
        end
        verdict = ask(card)
        case verdict["verdict"]
        when "ok" then { card: card, blocked: nil }
        when "fixed"
          fixed = fixed_card(card, verdict)
          return { card: card, blocked: "the fixed card could not be read" } unless fixed
          reason = @rules.check(fixed)
          { card: fixed, blocked: reason && "even after fixing, #{reason}" }
        when "blocked" then { card: card, blocked: verdict["reason"].to_s.strip.then { _1.empty? ? "it could identify the user" : _1 } }
        else { card: card, blocked: "the check's result could not be read" }
        end
      rescue StandardError => e
        @logger&.error("cleanse: #{e.class}: #{e.message}")
        { card: card, blocked: "the check failed" }
      end

      # The JSON object in the model's answer; {} when there is none.
      def self.parse(text)
        text = text.to_s.gsub(/```(?:json)?/, "")
        start = text.index("{")
        finish = text.rindex("}")
        return {} unless start && finish && finish > start
        obj = JSON.parse(text[start..finish])
        obj.is_a?(Hash) ? obj : {}
      rescue JSON::ParserError
        {}
      end

      private

      def ask(card)
        messages = [{ "role" => "system", "content" => PROMPT },
                    { "role" => "user", "content" => "# Research card\n#{JSON.generate(card)}" }]
        res = Inferences.with(stage: "cleanse") { @llm.chat(messages: messages, tools: nil, think: false) }
        verdict = self.class.parse(res.dig("message", "content"))
        @logger&.info("cleanse: #{verdict["verdict"].inspect} #{verdict["reason"]}")
        verdict
      end

      def fixed_card(card, verdict)
        question = verdict["question"].to_s.gsub(/\s+/, " ").strip
        return nil if question.empty? || question.length > Tools::MAX_QUESTION_CHARS
        queries = Array(verdict["queries"]).map { _1.to_s.gsub(/\s+/, " ").strip }.reject(&:empty?).uniq.first(Tools::MAX_QUERIES)
        urls = Array(verdict["urls"]).map(&:to_s) & card["urls"].to_a # may drop, never add
        { "question" => question, "queries" => queries, "urls" => urls }
      end
    end
  end
end
