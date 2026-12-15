module Mio
  # How to make Mio able to do something it cannot do yet (look things up
  # on the Web, ...), written in plain words: what to register (toolsets, a
  # Mindset) and what the user has to do. They ship with the server
  # (recipes/*.md) and are not edited; the assistant reads one and follows
  # it (read_recipe).
  #
  # The first line is a "# " heading: what the recipe makes Mio able to do.
  module Recipes
    DIR = File.expand_path("../../recipes", __dir__)
    NAME = /\A[a-z][a-z0-9-]{1,39}\z/

    # [[name, its heading]], in name order.
    def self.list(dir = DIR)
      return [] unless File.directory?(dir)
      Dir.children(dir).sort.filter_map do |file|
        name = file.delete_suffix(".md")
        next unless file.end_with?(".md") && NAME.match?(name)
        [name, File.foreach(File.join(dir, file), encoding: "UTF-8").first.to_s.delete_prefix("#").strip]
      end
    end

    # The recipe's text, or nil when there is none of that name.
    def self.read(name, dir = DIR)
      return nil unless name.is_a?(String) && NAME.match?(name)
      path = File.join(dir, "#{name}.md")
      File.file?(path) ? File.read(path, encoding: "UTF-8") : nil
    end
  end
end
