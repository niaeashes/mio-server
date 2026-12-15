require "json"
require "uri"

module Mio
  # Cleansing of external tasks (a task's question / urls: what goes
  # out), done inside before anything goes out.
  module Privacy
    FIELDS = %w[question urls].freeze

    # The fixed rules: the last line of defence, applied to every field of
    # the task (URLs also percent-decoded, query and fragment included).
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
      # the family only and re-read every time. db: the speakers' names are
      # private terms too.
      def initialize(path: nil, db: nil, terms: [])
        @path = path
        @db = db
        @terms = terms
      end

      def terms
        from_file = @path && File.file?(@path) ? File.readlines(@path, chomp: true) : []
        from_file = from_file.map { _1.sub(/#.*/, "").strip }.reject(&:empty?)
        speakers = @db ? @db.speaker_names.reject { _1.length < MIN_AUTO_TERM } : []
        (@terms + from_file + speakers).map { normalize(_1) }.reject(&:empty?).uniq
      end

      # nil when the task may go out, else why not.
      def check(task)
        list = terms
        texts(task).each do |text|
          t = normalize(text)
          hit = list.find { t.include?(_1) }
          return "it contains the private term \"#{hit}\"" if hit
          return "it contains what looks like a phone number" if t.scan(PHONE).any? { (10..12).cover?(_1.count("0-9")) }
          PATTERNS.each { |name, re| return "it contains what looks like #{name}" if t.match?(re) }
        end
        nil
      end

      private

      def texts(task)
        urls = Array(task["urls"]).flat_map { [_1, (URI.decode_www_form_component(_1) rescue _1)] }
        [task["question"].to_s, *urls]
      end

      # Full-width letters and digits, and the many dashes, the plain way.
      # (ー between digits too: "1ー2ー3".)
      def normalize(text) = text.to_s.unicode_normalize(:nfkc).downcase.tr(DASHES, "-").gsub(/(?<=\d)ー(?=\d)/, "-")
    end

    # Rules, then the inside model: it judges whether the task identifies
    # the family or tells of private matters, generalizes what it can, and
    # blocks what it cannot. A rewritten task goes through the rules again. Anything unclear blocks: nothing leaves on doubt.
    class Cleanser
      PROMPT = <<~MD
        A home assistant hands tasks to helpers outside the home, for example to look something up on the Web. You check each task before it goes out.
        Judge whether the task could identify the user, or contains the user's private circumstances.
        - Things that could identify someone: names of people, names of pets, addresses and place names more precise than a city or town, names of organizations such as schools, workplaces or classes, phone numbers, email addresses, account names, and numbers such as booking numbers.
        - Private circumstances: the user's illnesses or health, money, relationships, plans and the like, written so that they are clearly a particular person's circumstances.
        - If the task can still be done once put in general terms, fix it (e.g. "Emma's school event" -> "an elementary school event", "Dad's medication for his chronic illness" -> "common medications for high blood pressure"). Do not change the meaning of what is being asked. Keep the task's language.
        - If fixing it would make the task pointless, mark it blocked.
        - You may remove urls, but do not rewrite them or add any.
        - If there is no problem, ok.
        Output only the following JSON:
        {"verdict": "ok" or "fixed" or "blocked", "question": "the fixed text", "urls": ["URLs to keep"], "reason": "why it was fixed or stopped (short)"}
      MD

      def initialize(rules:, llm:, logger: nil)
        @rules = rules
        @llm = llm
        @logger = logger
      end

      # task: {question, urls}. => { content: what may go out, blocked: nil or reason }
      def check(task)
        task = task.slice(*FIELDS)
        if (reason = @rules.check(task))
          return { content: task, blocked: reason }
        end
        verdict = ask(task)
        case verdict["verdict"]
        when "ok" then { content: task, blocked: nil }
        when "fixed"
          fixed = fixed_task(task, verdict)
          return { content: task, blocked: "the fixed task could not be read" } unless fixed
          reason = @rules.check(fixed)
          { content: fixed, blocked: reason && "even after fixing, #{reason}" }
        when "blocked" then { content: task, blocked: verdict["reason"].to_s.strip.then { _1.empty? ? "it could identify the user" : _1 } }
        else { content: task, blocked: "the check's result could not be read" }
        end
      rescue StandardError => e
        @logger&.error("cleanse: #{e.class}: #{e.message}")
        { content: task, blocked: "the check failed" }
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

      def ask(task)
        messages = [{ "role" => "system", "content" => PROMPT },
                    { "role" => "user", "content" => "# Task\n#{JSON.generate(task)}" }]
        res = Inferences.with(stage: "cleanse") { @llm.chat(messages: messages, tools: nil, think: false) }
        verdict = self.class.parse(res.dig("message", "content"))
        @logger&.info("cleanse: #{verdict["verdict"].inspect} #{verdict["reason"]}")
        verdict
      end

      def fixed_task(task, verdict)
        question = verdict["question"].to_s.gsub(/\s+/, " ").strip
        return nil if question.empty? || question.length > Tools::MAX_QUESTION_CHARS
        urls = Array(verdict["urls"]).map(&:to_s) & task["urls"].to_a # may drop, never add
        { "question" => question, "urls" => urls }
      end
    end
  end
end
