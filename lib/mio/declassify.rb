require "uri"
require_relative "privacy"

module Mio
  # Whether what the inside wrote may cross as declassified
  # (Flow.declassify: the task's internal_read becomes declassified_read),
  # as if it held nothing of the users': taken in by a task that may then
  # query outside, or given to an endpoint not marked private; and whether
  # what one tool call would send outside may go without asking the users
  # (Tools#declassify_hold), which leaves the task as it is. The
  # judgment is this one function, as Endorse's is for what comes in; what
  # it looks at can grow without changing who relies on it. For now it
  # looks at one thing, privacy (Privacy), with fixed rules.
  module Declassify
    # Why the texts may not be declassified, or nil when they may. Each is
    # read as written and percent-decoded (a URL's query and fragment too).
    def self.denial(texts, privacy:) = judge(texts, privacy: privacy)&.last

    # The same as [kind, why]: kind says what was found without what it
    # was (Privacy#match), for the audit; why may quote it. nil when they
    # may cross. Decoding may give bytes that are no UTF-8 ("100%E3"):
    # those are read as replaced, the rest still checked.
    def self.judge(texts, privacy:)
      texts = Array(texts).map(&:to_s).flat_map { [_1, decoded(_1)] }
      kind, found = privacy.match(*texts)
      kind && [kind, "it contains #{found}"]
    end

    def self.decoded(text)
      URI.decode_www_form_component(text).force_encoding(Encoding::UTF_8).scrub
    rescue ArgumentError
      text
    end
    private_class_method :decoded
  end
end
