require "json"
require "time"
require_relative "urls"

module Mio
  # The tools that reach the Web: web_fetch (built in: Fetcher) and the
  # tools of the family's HTTP toolsets. A job uses them only as its Mindset
  # allows (Agent). What web_fetch may open is the job's own: the task's
  # urls, and the URLs that tools returned (fields of kind url in an HTTP
  # toolset's file), kept in the job's state with the titles seen.
  #
  # A task's result (write_document, Tools) is made into a note here
  # (note): its URLs and sources only those the job was allowed to open.
  class WebTools
    WEB_FETCH = {
      type: "function",
      function: {
        name: "web_fetch",
        description: "Returns the body of a Web page as Markdown. Only the task's URLs or URLs that came up in tool results.",
        parameters: {
          type: "object",
          properties: { url: { type: "string", description: "The URL to fetch" } },
          required: ["url"],
        },
      },
    }.freeze
    # The built-in Web tools; an HTTP toolset brings its own.
    TOOLS = [WEB_FETCH].freeze

    STATUS = { "web_search" => "Searching", "web_fetch" => "Reading a page" }.freeze
    MAX_SOURCES = 5
    # The longest a task's result may be.
    REPORT_CHARS = 3000

    # A job's state to begin with: it may open its task's urls.
    def self.state(urls = []) = { "allowed" => Array(urls).filter_map { URLs.normalize(_1) }.uniq, "titles" => {} }

    # http: {toolset name => HTTPToolset::Client} for the HTTP toolsets.
    def initialize(http: {}, fetcher: nil)
      @http = http
      @fetcher = fetcher
    end

    # Whether the tool is one of these in this Mindset.
    def handles?(name, mindset)
      set = mindset.toolset(name) or return false
      name == "web_fetch" || @http.key?(set.name)
    end

    # Runs a tool the Mindset allows; state is changed in place (what may be
    # opened from now on).
    def call(name, args, mindset:, state:)
      args = (JSON.parse(args) rescue {}) if args.is_a?(String)
      args = {} unless args.is_a?(Hash)
      set = mindset.toolset(name) or return "Error: unknown tool #{name}"
      return web_fetch(args["url"].to_s, state) if name == "web_fetch"
      client = @http[set.name] or return "Error: #{name} is not available"
      http_tool(client, name, args, state)
    end

    # A tool of an HTTP toolset: its items, numbered, one field a line.
    # URLs in fields of kind url may be fetched from now on.
    def http_tool(client, name, args, state)
      tool = client.definition.tools[name]
      items = client.call(name, args)
      return "No results." if items.empty?
      urls = tool.fields_of("url")
      title = tool.fields_of("title").first
      items.each do |item|
        urls.each do |f|
          u = URLs.normalize(item[f].to_s) or next
          state["allowed"] << u unless state["allowed"].include?(u)
          state["titles"][u] ||= item[title].to_s.strip if title && !item[title].to_s.strip.empty?
        end
      end
      items.each_with_index.map { |item, i| "#{i + 1}. #{tool.fields.keys.map { item[_1] }.join("\n   ")}" }.join("\n")
    rescue HTTPToolset::Error => e
      "Error: #{e.message}"
    rescue StandardError => e
      "Error: #{name} failed (#{e.class})"
    end

    def web_fetch(url, state)
      normalized = URLs.normalize(url)
      return "Error: the URL is not well-formed" unless normalized
      unless state["allowed"].include?(normalized)
        return "Error: this URL cannot be fetched. Only the task's URLs and URLs that came up in tool results can be fetched."
      end
      return "Error: web_fetch is not available" unless @fetcher
      page = @fetcher.fetch(normalized)
      text = page[:text].to_s
      return "Error: could not extract the body text" if text.strip.empty?
      state["titles"][normalized] = page[:title].to_s.strip unless page[:title].to_s.strip.empty?
      "Title: #{page[:title]}\nURL: #{normalized}\n\n#{text}"
    rescue StandardError => e
      "Error: fetching the page failed (#{e.message[0, 200]})"
    end

    # A task's result as it is kept: the text with a title, URLs the job was
    # not allowed to open taken out, cut to fit, then a Sources section we
    # write ourselves from the sources given (and the URLs a Sources part of
    # the text names) that the job was allowed to open. Raises when empty.
    def self.note(text, sources: [], question:, state:, chars: REPORT_CHARS)
      text = OpenAICompatible.strip_thinking(text.to_s).strip
      body, cited = split_sources(text)
      raise ArgumentError, "the document is empty" if body.empty?
      allowed = Array(state["allowed"])
      named = Array(sources).filter_map { URLs.normalize(_1.to_s) } + URLs.extract(cited)
      sources = (named & allowed).uniq.first(MAX_SOURCES)
      body = body.gsub(URLs::PATTERN) { |u| allowed.include?(URLs.normalize(u.sub(/[.,!?;:]+\z/, ""))) ? u : "(URL omitted)" }
      body = "# #{question.to_s.gsub(/\s+/, " ").strip}\n\n#{body}" unless body.match?(/\A#[ \t]+\S/)
      tail = sources.empty? ? "" : "\n\n## Sources\n#{sources.map { source_line(_1, state) }.join("\n")}"
      { "markdown" => "#{cut(body, [chars - tail.length, 200].max)}#{tail}", "sources" => sources }
    end

    # [body, the Sources part] (a "## Sources" section or a "Sources:" line
    # onwards; 出典 is the same in notes written in Japanese).
    def self.split_sources(text)
      m = text.match(/^\#{1,6}[ \t]*(?:Sources|出典)[^\n]*$|^[ \t]*(?:Sources|出典)[ \t]*[:：]/)
      return [text.strip, ""] unless m
      [m.pre_match.strip, m.post_match]
    end

    # "- [title](url)", the title from a tool's result or the page.
    def self.source_line(url, state)
      title = state.dig("titles", url).to_s.gsub(/[\[\]\n]/, " ").strip
      title.empty? ? "- #{url}" : "- [#{title[0, 80]}](#{url})"
    end

    # Cut at a line end when one is near enough, so the Markdown stays whole.
    def self.cut(text, room)
      return text if text.length <= room
      head = text[0, room - 1]
      nl = head.rindex("\n")
      head = head[0, nl] if nl && nl > room / 2
      "#{head.rstrip}…"
    end
  end
end
