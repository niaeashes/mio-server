require "yaml"

module Mio
  # persona.md = YAML front matter (name, avatar, fixed phrases) + the prompt body.
  # The file is optional and private (it is in .gitignore): without it there
  # is no name (nil) and the body is empty, so no character is added to the
  # system prompt.
  class Persona
    DEFAULT_ACKS = ["Got it"].freeze

    attr_reader :name, :avatar, :acks, :error_message, :body

    def self.load(path) = new(File.file?(path) ? File.read(path) : "")

    def initialize(text)
      meta = {}
      body = text
      if (m = text.match(/\A---\s*\n(.*?)\n---\s*\n/m))
        meta = YAML.safe_load(m[1]) || {}
        body = m.post_match
      end
      @name = meta["name"]&.to_s&.strip.then { _1.nil? || _1.empty? ? nil : _1 }
      @avatar = meta.fetch("avatar", "/avatar.svg")
      @acks = Array(meta["acks"]).then { _1.empty? ? DEFAULT_ACKS : _1 }
      @error_message = meta.fetch("error_message", "Sorry, I couldn't put a reply together.")
      @body = body.strip
    end

    def ack = acks.sample
  end
end
