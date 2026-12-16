module Mio
  class Tools
    # Setting Mio up for what it cannot do yet, as a recipe says: reading
    # the recipes, saving toolsets and Mindsets, and asking the user for a
    # credential.

    Tool.define "request_credential", status: "Asking for a key", ops: %i[meta_write],
      description: "Asks the user for a credential (an API key or the like) that a toolset needs, and waits until they enter it. The chat tells " \
                   "the user what it is for and how to get it, and the app shows a card to enter it in; the value goes from the app straight " \
                   "to the server, only ever to the place it is for, and you never see it. Its result says whether the key works (the server " \
                   "tries it), or that the user chose not to enter one. Use it when a toolset whose credential is not set is needed (status shows them).",
      parameters: {
        type: "object",
        properties: {
          name: { type: "string", description: "Which credential (status shows it on each toolset that uses one)" },
          about: { type: "string", description: "What it is for and how the user gets one, in a few sentences" },
          url: { type: "string", description: "A page where the user can get it or read about it (https)" },
        },
        required: %w[name about url],
      } do |args, context|
      request_credential(args, context)
    end

    Tool.define "read_recipe", status: "Reading a recipe",
      description: "Reads a recipe: how to make Mio able to do something it cannot do yet (such as looking things up on the Web), " \
                   "in plain steps: what to register and what the user has to do. Without name, lists the recipes.",
      parameters: {
        type: "object",
        properties: { name: { type: "string", description: "The recipe's name, as the list gives it (optional)" } },
      } do |args, _context|
      read_recipe(args["name"].to_s.strip)
    end

    Tool.define "save_toolset", status: "Saving a toolset", ops: %i[meta_write],
      description: "Saves a toolset: an HTTP API described as tools, so that a Mindset can name it. " \
                   "Give the definition a recipe gives, as it is. Saving the same name again updates it.",
      parameters: {
        type: "object",
        properties: { definition: { type: "string", description: "The definition, as YAML" } },
        required: %w[definition],
      } do |args, _context|
      save_toolset(args["definition"].to_s)
    end

    Tool.define "save_mindset", status: "Saving a Mindset", ops: %i[meta_write],
      description: "Saves a Mindset: what a task's job runs as (its prompt, its tools). A task goes to the Mindset whose description fits it. " \
                   "Saving the same name again updates it.",
      parameters: {
        type: "object",
        properties: {
          name: { type: "string", description: "Lowercase letters, digits and -" },
          description: { type: "string", description: "What it can do, in one or two sentences, and when to use it: tasks are matched against it, and the chat reads it to know what Mio can do" },
          prompt: { type: "string", description: "What its job is to do" },
          tools: { type: "array", items: { type: "string" }, description: "The built-in tools it uses, by name, as the recipe gives them" },
          toolsets: { type: "array", items: { type: "string" }, description: "The toolsets it uses (ones saved with save_toolset), by name" },
          llm: { type: "string", description: "The endpoint it runs on, a name in mio.yml's llms (optional; leave it out for the default)" },
        },
        required: %w[name description prompt],
      } do |args, _context|
      save_mindset(args)
    end

    # Asks the user for a declared slot (Credentials): what is asked for,
    # and where its value may go, is the slot's. The chat hears of it (an
    # event, with the task it was asked in) and tells the user; the app
    # shows a card to enter it in. A task's job waits (AWAIT) until the
    # key is entered and tried, or the user will not enter one: the server
    # gives the result (Setup). One that is set and works is not asked for
    # again; one that is set but does not work is.
    def request_credential(args, context = {})
      return "Error: credentials are not available" unless @credentials
      name = args["name"].to_s.strip
      about = args["about"].to_s.gsub(/\s+/, " ").strip
      url = args["url"].to_s.strip
      slot = @credentials.slot(name) or return unknown_credential(name)
      return "Error: about is empty: say what it is for and how the user gets one" if about.empty?
      return "Error: url must be an https URL" unless Credentials.origin(url)
      again = false
      if @credentials.usable?(name)
        why = @setup&.toolset_why(slot.toolset)
        unless why
          return "#{name} is already set, and it works; nothing was asked. To replace it, a user enters a new value in the app.\n" +
                 Tools.in_answer("say the key is already there; nothing is needed from the users for it.")
        end
        again = true # set, but it does not work: a new one is asked for
      end
      @credentials.request(name, purpose: about, again: again)
      task = task_of(context)
      @chats&.post_event("credential_requested", { "credential" => name, "about" => about, "url" => url, "origin" => slot.origin,
                                                   "task" => task&.dig("id") }.compact)
      return AWAIT if task
      "Asked the user for #{name}: the chat tells them, and they enter it in the app. " \
        "Its value is sent only to #{slot.origin}, and you will never see it.\n" +
        Tools.in_answer("say the key was asked for, and that what needs it can be used once the users have entered it.")
    end

    # Without a name, the recipes there are, with what the user chooses
    # for each; with one, its text.
    def read_recipe(name)
      if name.empty?
        list = Recipes.all(@recipes)
        return "There are no recipes." if list.empty?
        return "Recipes (read one with read_recipe(name)):\n#{list.map(&:describe).join("\n")}"
      end
      Recipes.read(name, @recipes) || "Error: there is no recipe named #{name} (read_recipe without a name lists them)"
    end

    # Straight to active: a Mindset can name it from now on. It is checked
    # now when its key is set (or it needs none), else once the user
    # enters it (Setup): an MCP toolset's tools are listed from its server
    # and pinned then. The Mindsets that name it follow how that went.
    def save_toolset(definition)
      return "Error: toolsets are not available" unless @toolsets
      d = @toolsets.register(definition)
      d = @setup.toolset_saved(d.name) || d if @setup
      why = @setup&.toolset_why(d.name)
      note = if d.slot && !@credentials&.usable?(d.slot.name)
               " It is checked#{", and its tools listed from the server," if d.is_a?(MCPToolset)} once the user enters the credential #{d.slot.name}."
             elsif why
               " It does not work yet: #{why}."
             else
               ""
             end
      "Saved toolset #{d.name} (#{d.origin}; tools: #{d.tools.keys.join(", ").then { _1.empty? ? "none yet" : _1 }}; does: #{d.ops.join(", ")}" \
        "#{"; needs the credential #{d.slot.name}, which the user enters in the app" if d.slot}). A Mindset can name it now.#{note}\n" +
        Tools.in_answer("name the service it reaches (#{d.origin}), and whether a key is still needed for it.")
    rescue HTTPToolset::Error => e
      "Error: #{e.message}"
    end

    # A new one, or the one of that name replaced.
    def save_mindset(args)
      return "Error: mindsets are not available" unless @mindsets
      name = args["name"].to_s.strip
      fields = { "description" => args["description"], "prompt" => args["prompt"], "tools" => list_arg(args["tools"]).map(&:strip),
                 "toolsets" => list_arg(args["toolsets"]).map(&:strip), "llm" => args["llm"] }
      e = @mindsets.update(name, fields) || @mindsets.create(name, fields)
      none = ->(list) { Array(list).join(", ").then { _1.empty? ? "none" : _1 } }
      saved = "Saved Mindset #{e["name"]} (tools: #{none.(e["tools"])}; toolsets: #{none.(e["toolsets"])})."
      if e["pending"]
        "#{saved} It cannot be used yet: #{e["pending"]}. Once that is done, a task whose question fits its description goes to it.\n" +
          Tools.in_answer("say what it will let Mio do (its description), and that it cannot until what it waits for is done.")
      else
        "#{saved} A task whose question fits its description goes to it from now on.\n" +
          Tools.in_answer("say what Mio can now do (its description).")
      end
    rescue ArgumentError => e
      "Error: #{e.message}"
    end

    private

    # The names request_credential takes, so a wrong one can be put right.
    def unknown_credential(name)
      names = @credentials.slots.map(&:name).sort
      return "Error: there is no credential named #{name}; no active toolset needs one" if names.empty?
      "Error: there is no credential named #{name}. The names it takes: #{names.join(", ")}"
    end
  end
end
