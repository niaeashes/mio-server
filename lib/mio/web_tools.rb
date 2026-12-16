require "json"
require "time"
require_relative "urls"
require_relative "tool"

module Mio
  # The tools that reach the Web: web_fetch (built in: Fetcher) and the
  # tools of the user's HTTP and MCP toolsets. A job uses them only as its
  # Mindset allows (Agent). What web_fetch may open is the job's own: the
  # task's urls, and the URLs that tools returned (fields of kind url in an
  # HTTP toolset's file; any URL in an MCP tool's text), kept in the job's
  # state.
  class WebTools
    # The one built-in Web tool; an HTTP toolset brings its own. It is run
    # here (call), not by Tools: it has no handler. A URL the user gave the
    # task is the user's choice: nothing of the model's goes out with it.
    # Any other (one a tool result gave) was chosen by the model among
    # others, which can carry something out: a query.
    Tool.define "web_fetch", status: "Reading a page", may: %i[external_fetch external_query],
      ops: ->(args, context) { Array(context[:given]).include?(URLs.normalize(args["url"].to_s)) ? %i[external_fetch] : %i[external_query] },
      description: "Returns the body of a Web page as Markdown. Only the task's URLs or URLs that came up in tool results.",
      parameters: {
        type: "object",
        properties: { url: { type: "string", description: "The URL to fetch" } },
        required: ["url"],
      }

    # A job's state to begin with: it may open its task's urls.
    def self.state(urls = []) = { "allowed" => Array(urls).filter_map { URLs.normalize(_1) }.uniq }

    # http: {toolset name => HTTPToolset::Client / MCPToolset::Client}.
    def initialize(http: {}, fetcher: nil)
      @http = http
      @fetcher = fetcher
    end

    # Whether the tool is one of these in this Mindset.
    def handles?(name, mindset)
      return mindset.tools.include?(name) if name == "web_fetch"
      set = mindset.toolset(name) or return false
      @http.key?(set.name)
    end

    # Runs a tool the Mindset allows; state is changed in place (what may be
    # opened from now on).
    def call(name, args, mindset:, state:)
      args = (JSON.parse(args) rescue {}) if args.is_a?(String)
      args = {} unless args.is_a?(Hash)
      return web_fetch(args["url"].to_s, state) if name == "web_fetch" && mindset.tools.include?(name)
      set = mindset.toolset(name) or return "Error: unknown tool #{name}"
      client = @http[set.name] or return "Error: #{name} is not available"
      return mcp_tool(client, name, args, state) if client.is_a?(MCPToolset::Client)
      http_tool(client, name, args, state)
    end

    # A tool of an MCP toolset: the text it gave. URLs in it may be fetched
    # from now on, as an HTTP toolset's fields of kind url.
    def mcp_tool(client, name, args, state)
      text = client.call(name, args)
      URLs.extract(text).each { |u| state["allowed"] << u unless state["allowed"].include?(u) }
      text
    rescue HTTPToolset::Error => e
      "Error: #{e.message}"
    rescue StandardError => e
      "Error: #{name} failed (#{e.class})"
    end

    # A tool of an HTTP toolset: its items, numbered, one field a line.
    # URLs in fields of kind url may be fetched from now on.
    def http_tool(client, name, args, state)
      tool = client.definition.tools[name]
      items = client.call(name, args)
      return "No results." if items.empty?
      urls = tool.fields_of("url")
      items.each do |item|
        urls.each do |f|
          u = URLs.normalize(item[f].to_s) or next
          state["allowed"] << u unless state["allowed"].include?(u)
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
      "Title: #{page[:title]}\nURL: #{normalized}\n\n#{text}"
    rescue StandardError => e
      "Error: fetching the page failed (#{e.message[0, 200]})"
    end
  end
end
