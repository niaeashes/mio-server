module Mio
  # What of the users' is private: the private terms (a file only the user
  # edits, and the speakers' names), and what looks like a phone number,
  # an email address, a postal code or a street address. It only says what
  # it finds in a text; whether the text may then cross is for whoever
  # asks (Declassify).
  class Privacy
    PATTERNS = {
      "an email address" => /[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/,
      "a postal code" => /〒\s*\d{3}-?\d{4}|(?<![\d-])\d{3}-\d{4}(?![\d-])/,
      "a street address" => /[\d一二三四五六七八九十]+\s*丁目|\d+\s*番地|\d+\s*番\s*\d+\s*号|(?<![\d-])\d{1,3}-\d{1,4}-\d{1,4}(?![\d-])/,
    }.freeze
    # Candidates for phone numbers; ones with 10 to 12 digits (+81 included) are private.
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

    # The first private thing the texts hold, as a phrase ("the private
    # term \"…\"", "what looks like a phone number"), or nil.
    def find(*texts) = match(*texts)&.last

    # The same as [kind, phrase], or nil. kind names what it is without
    # what was found ("private_term", "phone_number", "email_address"...),
    # for where the phrase may not go (Audit).
    def match(*texts)
      list = terms
      texts.each do |text|
        t = normalize(text)
        hit = list.find { t.include?(_1) }
        return ["private_term", "the private term \"#{hit}\""] if hit
        return ["phone_number", "what looks like a phone number"] if t.scan(PHONE).any? { (10..12).cover?(_1.count("0-9")) }
        PATTERNS.each { |name, re| return [name.sub(/\Aan? /, "").tr(" ", "_"), "what looks like #{name}"] if t.match?(re) }
      end
      nil
    end

    private

    # Full-width letters and digits, and the many dashes, the plain way.
    # (ー between digits too: "1ー2ー3".)
    def normalize(text) = text.to_s.unicode_normalize(:nfkc).downcase.tr(DASHES, "-").gsub(/(?<=\d)ー(?=\d)/, "-")
  end
end
