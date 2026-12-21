require "yaml"

module Mio
  # A Markdown file with YAML front matter (skills, Mindsets, documents,
  # persona.md): "---", the YAML mapping, "---", then the body.
  module FrontMatter
    PATTERN = /\A---[ \t]*\r?\n(.*?)^---[ \t]*\r?\n?/m

    # [meta (string keys), body]. A missing front matter, or one that is
    # not a YAML mapping, is no front matter: [{}, the whole text]. strict:
    # a front matter that is not valid YAML raises instead.
    def self.split(text, permitted_classes: [], strict: false)
      text = text.delete_prefix("﻿")
      m = text.match(PATTERN) or return [{}, text]
      meta = begin
        YAML.safe_load(m[1], permitted_classes:, aliases: false)
      rescue Psych::Exception
        raise if strict
        nil
      end
      meta.is_a?(Hash) ? [meta.transform_keys(&:to_s), m.post_match] : [{}, text]
    end
  end
end
