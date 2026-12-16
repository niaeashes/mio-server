module Mio
  # How to make Mio able to do something it cannot do yet (look things up
  # on the Web, ...), written in plain words: what to register (toolsets, a
  # Mindset), what to ask the users, and what they have to do. They ship
  # with the server (recipes/*.md) and are not edited. The router looks
  # among them when no Mindset can carry a task out, and proposes one
  # (Router); the assistant reads one and follows it (read_recipe).
  #
  # The first line is a "# " heading: what the recipe makes Mio able to do.
  module Recipes
    DIR = File.expand_path("../../recipes", __dir__)
    NAME = /\A[a-z][a-z0-9-]{1,39}\z/

    Recipe = Data.define(:name, :heading) do
      def describe = "- #{name}: #{heading}"
    end

    # Every recipe, in name order.
    def self.all(dir = DIR)
      return [] unless File.directory?(dir)
      Dir.children(dir).sort.filter_map do |file|
        name = file.delete_suffix(".md")
        next unless file.end_with?(".md") && NAME.match?(name)
        Recipe.new(name:, heading: File.foreach(File.join(dir, file), encoding: "UTF-8").first.to_s.delete_prefix("#").strip)
      end
    end

    # [[name, its heading]], in name order.
    def self.list(dir = DIR) = all(dir).map { [_1.name, _1.heading] }

    # The recipe of that name, or nil.
    def self.get(name, dir = DIR) = name.is_a?(String) && NAME.match?(name) ? all(dir).find { _1.name == name } : nil

    # The recipe's text, or nil when there is none of that name.
    def self.read(name, dir = DIR)
      return nil unless name.is_a?(String) && NAME.match?(name)
      path = File.join(dir, "#{name}.md")
      File.file?(path) ? File.read(path, encoding: "UTF-8") : nil
    end
  end
end
