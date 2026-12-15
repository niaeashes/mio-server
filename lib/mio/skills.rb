require "yaml"

module Mio
  # How to handle a situation (a request Mio is not sure it can carry out,
  # ...), written in plain words for a model to follow. They ship with the
  # server (skills/*.md) and are not edited; a job reads one when it fits
  # (load_skill). Unlike a recipe (Recipes), which is carried out as a task
  # to make Mio able to do something new, a skill is read and followed
  # there and then.
  #
  # Front matter: description, when to use it (listed in load_skill's own
  # description); the body is the skill.
  module Skills
    DIR = File.expand_path("../../skills", __dir__)
    NAME = /\A[a-z][a-z0-9-]{1,39}\z/

    # [[name, description]], in name order.
    def self.list(dir = DIR)
      return [] unless File.directory?(dir)
      Dir.children(dir).sort.filter_map do |file|
        name = file.delete_suffix(".md")
        next unless file.end_with?(".md") && NAME.match?(name)
        [name, parse(File.join(dir, file)).first["description"].to_s.gsub(/\s+/, " ").strip]
      end
    end

    # The skill's text (without its front matter), or nil.
    def self.read(name, dir = DIR)
      return nil unless name.is_a?(String) && NAME.match?(name)
      path = File.join(dir, "#{name}.md")
      File.file?(path) ? parse(path).last : nil
    end

    # [front matter, body]
    def self.parse(path)
      text = File.read(path, encoding: "UTF-8")
      m = text.match(/\A---\r?\n(.*?)^---[ \t]*\r?\n?/m)
      meta = m && (YAML.safe_load(m[1], permitted_classes: [], aliases: false) rescue nil)
      meta.is_a?(Hash) ? [meta, m.post_match.strip] : [{}, text.strip]
    end
  end
end
