require "uri"

module Mio
  # web_fetch may only open URLs that a tool returned (a field of kind url)
  # or that a family member pasted. This keeps an injected prompt from smuggling data
  # out through a URL the model made up.
  module URLs
    PATTERN = %r{https?://[^\s<>"'「」『』（）()、。]+}

    module_function

    # Canonical form used both when recording and when checking.
    def normalize(url)
      uri = URI.parse(url.to_s.strip)
      return nil unless uri.is_a?(URI::HTTP) && uri.host && !uri.host.empty?
      uri.fragment = nil
      uri.scheme = uri.scheme.downcase
      uri.host = uri.host.downcase
      uri.path = "/" if uri.path.empty?
      uri.to_s
    rescue URI::Error
      nil
    end

    def extract(text)
      text.to_s.scan(PATTERN).map { normalize(_1.sub(/[.,!?;:]+\z/, "")) }.compact.uniq
    end
  end
end
