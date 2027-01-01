module Mio
  class Tools
    # The tools that reach the Web: web_fetch (built in: Fetcher) and the
    # tools of the user's HTTP and MCP toolsets (toolset_tool), which a job
    # has only as its Mindset says. What web_fetch may open is the task's
    # own (openable): its urls, and the URLs that tools returned (fields of
    # kind url in an HTTP toolset's file; any URL in an MCP tool's text),
    # kept on the task (tasks.state) so a job that goes on later still has
    # them.

    # A URL the user gave the task is the user's choice: nothing of the
    # model's goes out with it. Any other (one a tool result gave) was
    # chosen by the model among others, which can carry something out: a
    # query. Such a URL is checked before it is opened (declassify_hold).
    # What the page gives is checked before it is given (endorse_hold).
    Tool.define "web_fetch", status: "Reading a page", may: %i[external_fetch external_query],
      ops: ->(args, context) { Array(context[:given]).include?(URLs.normalize(args["url"].to_s)) ? %i[external_fetch] : %i[external_query] },
      description: "Returns a Web page as the server sends it (HTML as it is), cut at a length. Only the task's URLs or URLs that came up in tool results.",
      parameters: {
        type: "object",
        properties: { url: { type: "string", description: "The URL to fetch" } },
        required: ["url"],
      },
      resume: ->(args, context) {
        (url = URLs.normalize(args["url"].to_s)) &&
          (endorse_resumed(context) { |text, kept| fetch_taken(url, text, kept) } ||
           declassify_resumed(context, [url]) { web_fetch(url, context, checked: true) })
      },
      request: ->(_args, context) { endorse_request(context) || declassify_request(context) } do |args, context|
      web_fetch(args["url"].to_s, context)
    end

    # One tool of a toolset (Mindsets::Toolset) as a Tool: what the model
    # sees of it and what it does (ops) are its file's; a call goes to the
    # toolset's client (clients), once what it sends (its arguments) is
    # checked (declassify_hold), and what comes back is checked before it
    # is given (endorse_hold). Leave to send is for where it goes as the
    # users were shown it (toolset_to, with the origin): sent where the
    # file says now, it is sent only if that is still there.
    def self.toolset_tool(set, name)
      fn = set.definitions.map { _1[:function] }.find { _1[:name] == name } || {}
      Tool.build(name, status: "Using a tool", description: fn[:description].to_s, parameters: fn[:parameters] || Tool::NO_PARAMETERS,
                       ops: set.ops,
                       resume: ->(args, context) {
                         endorse_resumed(context) { |text, kept, rewritten| taken_from_toolset(context, text, kept, rewritten) } ||
                           declassify_resumed(context, Tools.leaves(args), to: toolset_to(set.name, name)) {
                             toolset_call(set.name, name, args, context)
                           }
                       },
                       request: ->(_args, context) { endorse_request(context) || declassify_request(context) }) do |args, context|
        declassify_hold(context, Tools.leaves(args), to: toolset_to(set.name, name)) || toolset_call(set.name, name, args, context)
      end
    end

    # The strings in a call's arguments, at any depth (what it would send),
    # in order, an object's keys too (they are sent as well); other values
    # as JSON gives them.
    def self.leaves(value)
      case value
      when Hash then value.flat_map { |k, v| [k.to_s, *leaves(v)] }
      when Array then value.flat_map { leaves(_1) }
      when String then [value]
      when nil then []
      else [JSON.generate(value)]
      end
    end

    private

    # checked: what it sends was let out already (declassify_resumed).
    def web_fetch(url, context, checked: false)
      normalized = URLs.normalize(url)
      return "Error: the URL is not well-formed" unless normalized
      unless openable(context).include?(normalized)
        return "Error: this URL cannot be fetched. Only the task's URLs and URLs that came up in tool results can be fetched."
      end
      return "Error: web_fetch is not available" unless @fetcher
      unless checked || given_urls(context).include?(normalized)
        held = declassify_hold(context, [normalized], to: normalized) and return held
      end
      text = @fetcher.fetch(normalized).to_s
      return "Error: the page is empty" if text.strip.empty?
      held = endorse_hold(context, text, from: normalized) and return held
      fetched(normalized, text)
    rescue StandardError => e
      # What went wrong may quote the server (its Content-Type, where it
      # redirects to): it is checked as what came back is.
      message = e.message[0, 200]
      held = endorse_hold(context, message, from: "the error fetching #{normalized}", kept: { "failed" => true }) and return held
      fetch_failed(message)
    end

    # A page as web_fetch gives it: in an envelope (Endorse), as all that
    # is taken in from outside.
    def fetched(url, text) = "URL: #{url}\n\n#{Endorse.envelope(text, source: url)}"

    def fetch_failed(message) = "Error: fetching the page failed (#{message})"

    # What web_fetch took in, once taken in (endorse_resumed): the page, or
    # what went wrong.
    def fetch_taken(url, text, kept) = kept["failed"] ? fetch_failed(text) : fetched(url, text)

    # What a toolset's tool gave, once taken in (endorse_resumed): the URLs
    # it named may be fetched from now on (kept: those of what came back;
    # what the users wrote in its place, those in it). kept["failed"]: the
    # text is what went wrong, and names nothing to fetch.
    def taken_from_toolset(context, text, kept, rewritten)
      return "Error: #{text}" if kept["failed"]
      allow_urls(context, rewritten ? URLs.extract(text) : Array(kept["urls"]))
      Endorse.envelope(text, source: kept["source"] || "the toolset")
    end

    # Where a call of the tool name of the toolset named set goes, as the
    # users read it when asked for leave: with the origin its client sends
    # to now.
    def toolset_to(set, name)
      origin = @clients[set]&.definition&.origin
      "#{name} of the toolset #{set}#{" (#{origin})" if origin}"
    end

    # A tool of the toolset named set, by its client (HTTPToolset::Client,
    # MCPToolset::Client).
    def toolset_call(set, name, args, context)
      client = @clients[set] or return "Error: #{name} is not available"
      text, urls = client.is_a?(MCPToolset::Client) ? mcp_tool(client, name, args) : http_tool(client, name, args)
      source = "#{set} #{name}"
      held = endorse_hold(context, text, from: "#{name} of the toolset #{set}", kept: { "urls" => urls, "source" => source }) and
        return held
      allow_urls(context, urls)
      Endorse.envelope(text, source: source)
    rescue HTTPToolset::Error => e
      # What went wrong may quote the server (an MCP tool's error): it is
      # checked as what came back is.
      held = endorse_hold(context, e.message, from: "the error #{name} of the toolset #{set} gave", kept: { "failed" => true }) and
        return held
      "Error: #{e.message}"
    rescue StandardError => e
      "Error: #{name} failed (#{e.class})"
    end

    # A tool of an MCP toolset: [the text it gave, the URLs in it], which
    # may be fetched from now on, as an HTTP toolset's fields of kind url.
    def mcp_tool(client, name, args)
      text = client.call(name, args)
      [text, URLs.extract(text)]
    end

    # A tool of an HTTP toolset: [its items, numbered, one field a line;
    # the URLs in fields of kind url], which may be fetched from now on.
    def http_tool(client, name, args)
      tool = client.definition.tools[name]
      items = client.call(name, args)
      return ["No results.", []] if items.empty?
      fields = tool.fields_of("url")
      urls = items.flat_map { |item| fields.filter_map { URLs.normalize(item[_1].to_s) } }
      [items.each_with_index.map { |item, i| "#{i + 1}. #{tool.fields.keys.map { item[_1] }.join("\n   ")}" }.join("\n"), urls]
    end

    # What the job may open with web_fetch: what its task kept, or at first
    # its task's urls. A job of no task opens nothing.
    def openable(context)
      task = task_of(context) or return []
      task.dig("state", "allowed") || Tasks.urls(task).uniq
    end

    # The URLs the user gave the task (Tasks.urls).
    def given_urls(context)
      task = task_of(context) or return []
      Tasks.urls(task)
    end

    # These URLs (normalized) may be opened from now on by the task's job.
    def allow_urls(context, urls)
      return unless context[:task_id]
      list = openable(context)
      added = urls.uniq - list
      @db.set_task_state(context[:task_id], { "allowed" => list + added }) unless added.empty?
    end
  end
end
