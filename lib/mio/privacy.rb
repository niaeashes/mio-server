require "uri"

module Mio
  # What must not leave the house (a task's question / urls: what goes
  # out). Only the fixed rules for now: the cleansing of external tasks by
  # a model is to be written again, as a Mindset (every call to a model is
  # one: Inferences).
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
      # the user only and re-read every time. db: the speakers' names are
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
  end
end
