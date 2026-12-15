require "json"
require_relative "urls"

module Mio
  # The tools offered to the inside model (the one that holds the family's
  # data). Nothing here talks to the Web: web_search / web_fetch belong to
  # Research, the outside, and the inside asks for them with create_task.
  # Each returns plain text for a "tool" message.
  class Tools
    DEFINITIONS = [
      {
        type: "function",
        function: {
          name: "create_task",
          description: "Registers a task (something to be done). " \
                       "kind: research looks something up on the Web now; the result does not come back here, it arrives separately later. " \
                       "A research task's content is sent outside, so write it in sentences that make sense without the conversation, " \
                       "and leave out anything that could identify the user (names, addresses, school names, workplaces, contact details, etc.) and the user's private circumstances. " \
                       "Do not use it for what you can answer from your own knowledge. " \
                       "kind: todo does something at a set time (at), once or repeating; the user is always told then. " \
                       "Use todo only when the user asks for something at a set time.",
          parameters: {
            type: "object",
            properties: {
              kind: { type: "string", enum: %w[research todo], description: "research (research on the Web, now) or todo (something to do at a set time). Defaults to research" },
              question: { type: "string", description: "research: what to find out. One sentence that makes sense without the conversation. Use absolute dates. Examples: \"Weather forecast for Tokyo on December 14, 2026\", \"Typical length of elementary school winter break\"" },
              queries: { type: "array", items: { type: "string" }, description: "research: candidate search terms (up to 3)" },
              urls: { type: "array", items: { type: "string" }, description: "research: URLs the user pasted in the message being answered or in the visible conversation that need reading (optional)" },
              text: { type: "string", description: "todo: what to do at that time. Write the action, not the message. Examples: \"Look up the weather and report it\", \"Say it is time to take out the trash\"" },
              at: { type: "string", description: "todo: when to do it. An absolute ISO8601 time (e.g. 2026-12-13T07:00:00+09:00). Work out \"tomorrow morning\" and the like from when the message was received" },
              repeat: { type: "string", enum: %w[daily weekdays weekly], description: "todo: repeat (every day / weekdays / every week). Leave out for a one-off" },
            },
          },
        },
      },
      {
        type: "function",
        function: {
          name: "status",
          description: "Shows the current state in one go (read only): the job history (last 10, with time taken and speed), tasks (in progress, and those finished in the last 24 hours), " \
                       "scheduled tasks (with their #id), recent documents (name and location only; no content), and the heartbeat checklist (numbered). " \
                       "Use it before saying whether research or a request is in progress, finished or registered, and before cancelling a task or removing a checklist item.",
          parameters: { type: "object", properties: {} },
        },
      },
      {
        type: "function",
        function: {
          name: "read_history",
          description: "Reads n exchanges with the user from before the visible conversation, newest first. Without before_id, it reads from just before the visible conversation. " \
                       "To read further back, pass the smallest ID returned as before_id.",
          parameters: {
            type: "object",
            properties: {
              before_id: { type: "integer", description: "Read exchanges before this ID (optional)" },
              n: { type: "integer", description: "How many exchanges to read (default 10, max 20)" },
            },
          },
        },
      },
      {
        type: "function",
        function: {
          name: "search_history",
          description: "Searches exchanges with the user from before the visible conversation by words. Returns messages containing any of the space-separated words. " \
                       "What comes around a hit can be read with read_history(before_id=the hit's ID + 1).",
          parameters: {
            type: "object",
            properties: { query: { type: "string", description: "Words to search for, separated by spaces if more than one" } },
            required: ["query"],
          },
        },
      },
      {
        type: "function",
        function: {
          name: "join_previous_session",
          description: "Joins the current session to the session just before it, which was split off after a gap in time. Once joined, the conversation of that session becomes visible. " \
                       "Use it only when the latest message starts with a note about the previous session and the current topic continues it (when \"that thing earlier\", \"it\" and the like refer to that session). " \
                       "Only the session just before can be joined, and only once. For anything earlier, read with read_history / search_history.",
          parameters: { type: "object", properties: {} },
        },
      },
      {
        type: "function",
        function: {
          name: "edit_heartbeat",
          description: "Adds or removes items in the heartbeat checklist (reviewed every few hours; if there is something to tell, the user is contacted). " \
                       "See the list and numbers with status. Use only when the user asks.",
          parameters: {
            type: "object",
            properties: {
              add: { type: "string", description: "The item to add. One sentence: what to watch, and when to report. Example: \"If rain looks likely in Tokyo, say so in the morning\"" },
              remove: { type: "integer", description: "The number of the item to remove (as shown by status)" },
            },
          },
        },
      },
      {
        type: "function",
        function: {
          name: "cancel_task",
          description: "Cancels a scheduled task, so it no longer runs (a repeating one stops for good). See the tasks and their #id with status. " \
                       "Use only when the user says it is no longer needed.",
          parameters: {
            type: "object",
            properties: { id: { type: "integer", description: "The task's id (the number after # in status)" } },
            required: ["id"],
          },
        },
      },
      {
        type: "function",
        function: {
          name: "propose_mindset",
          description: "Proposes a mindset: a way of working, outside, on tasks of one sort (its own instructions, model and limits). " \
                       "It cannot be used until a family member approves it in the app. Once approved, tasks it fits are done with it. " \
                       "Its instructions go outside with every task, so leave out anything about the user or the family. " \
                       "Use only when the user asks for it. Proposing the same name again replaces the proposal.",
          parameters: {
            type: "object",
            properties: {
              name: { type: "string", description: "Lowercase letters, digits and -, e.g. \"price-compare\"" },
              description: { type: "string", description: "What it is for, in one sentence (shown to the family when they approve it)" },
              prompt: { type: "string", description: "The instructions: what to look into for a task, and what to write in the result" },
              toolsets: { type: "array", items: { type: "string" }, description: "The toolsets it uses (status lists the active ones; default: tavily and fetch)" },
              llm: { type: "string", description: "The name of the model to use (one of the server's settings; optional)" },
              max_tool_steps: { type: "integer", description: "At most this many rounds of tool use per task (optional)" },
              timeout_minutes: { type: "integer", description: "Stop using tools after this many minutes (optional)" },
            },
            required: %w[name description prompt],
          },
        },
      },
      {
        type: "function",
        function: {
          name: "propose_toolset",
          description: "Proposes a toolset: an HTTP API (JSON) described as tools, so that a mindset can use it. " \
                       "It cannot be used until a family member approves it in the app. Use only when the user asks for it. " \
                       "The definition is YAML: name, description, origin (https://host), credential (header, scheme, purpose; only if the API needs a key), " \
                       "traits (private_input: whether it touches the family's data; effect: read / write / world; egress: internal only for a place that holds " \
                       "the family's data already, such as their own mailbox, else leave it out), and tools, each with name, description, " \
                       "parameters (a JSON schema object), request (method, path, query or json, where \"{{args.<name>}}\" is an argument) and " \
                       "response (items: the path to the list, or to an object of same-length lists; fields: name => path, or {from, max_chars, kind: url / title}). " \
                       "Proposing the same name again replaces the proposal.",
          parameters: {
            type: "object",
            properties: { definition: { type: "string", description: "The definition, as YAML" } },
            required: %w[definition],
          },
        },
      },
      {
        type: "function",
        function: {
          name: "find_practices",
          description: "Finds the practices (how a service is best set up, shipped with the server) that meet a need, " \
                       "such as \"search the web\" or \"weather\", and how far each is set up. Use it before writing a toolset by hand.",
          parameters: {
            type: "object",
            properties: { need: { type: "string", description: "What the user wants to be able to do" } },
            required: %w[need],
          },
        },
      },
      {
        type: "function",
        function: {
          name: "follow_practice",
          description: "Takes the next step of a practice that Mio can take (propose its toolset, ask for its credential, " \
                       "propose the mindset change it needs) and says what the family has to do next. Call it again after they have. " \
                       "Use only when the user asks to set something up.",
          parameters: {
            type: "object",
            properties: { name: { type: "string", description: "The practice's name (find_practices lists them)" } },
            required: %w[name],
          },
        },
      },
      {
        type: "function",
        function: {
          name: "request_credential",
          description: "Asks the family to enter a credential (an API key or the like) that a tool needs. A form appears in the chat; " \
                       "the value goes from the app straight to the server, only ever to the place it is for, and you never see it. " \
                       "Use it when the user asks, or when status shows a credential that is needed but not set. " \
                       "Never ask the user to write a key or password in the chat.",
          parameters: {
            type: "object",
            properties: {
              name: { type: "string", description: "Which credential (status lists them)" },
            },
            required: %w[name],
          },
        },
      },
    ].freeze

    STATUS = {
      "read_history" => "Rereading earlier conversation", "search_history" => "Searching earlier conversation",
      "edit_heartbeat" => "Updating the heartbeat", "cancel_task" => "Cancelling a task",
      "create_task" => "Registering a task", "status" => "Checking the records",
      "join_previous_session" => "Recalling earlier conversation", "propose_mindset" => "Writing a proposal",
      "request_credential" => "Asking for a key", "propose_toolset" => "Writing a proposal",
      "find_practices" => "Looking for a way to set it up", "follow_practice" => "Setting it up",
    }.freeze

    # Names from before; replies in the history still show them.
    OLD_NAMES = { "request_research" => "create_task" }.freeze

    MAX_QUERIES = 3
    MAX_QUESTION_CHARS = 200
    MAX_TASKS_PER_JOB = 3

    HISTORY_DEFAULT_TURNS = 10
    HISTORY_MAX_TURNS = 20
    SEARCH_MAX_HITS = 10
    SEARCH_HIT_CHARS = 300
    MAX_SEARCH_TERMS = 5
    NO_LIMIT = 2**62 # "before" when there is no visible window (tests, direct calls)

    # history_max_chars caps what read_history / search_history return:
    # uncached prefill is slow.
    # heartbeat_items: a Heartbeat::Items, for edit_heartbeat.
    # task_desk: a TaskDesk, for create_task, cancel_task and status.
    # documents: a Documents, for status.
    # sessions: a Sessions, for join_previous_session.
    # mindsets: a Mindsets::Store, for propose_mindset, create_task and status.
    # credentials: a Credentials::Store, for request_credential and status;
    # hub: where the form in the chat is published.
    # toolsets: an HTTPToolset::Store, for propose_toolset and status.
    # practices_dir: where the practices are (Practices).
    def initialize(db:, assistant_name: nil, history_max_chars: 3000, heartbeat_items: nil, task_desk: nil,
                   documents: nil, sessions: nil, mindsets: nil, credentials: nil, hub: nil, toolsets: nil,
                   practices_dir: Practices::DIR)
      @db = db
      @practices_dir = practices_dir
      @toolsets = toolsets
      @mindsets = mindsets
      @credentials = credentials
      @hub = hub
      @sessions = sessions
      @heartbeat_items = heartbeat_items
      @task_desk = task_desk
      @documents = documents
      @assistant_name = assistant_name
      @history_max_chars = history_max_chars
    end

    # The tools a job going to this inside Mindset may use, narrowed by
    # taint. A job started from untrusted input (inspect) is tainted from
    # the start: it may look, but may not change anything nor start another
    # task (no chains of tasks).
    def definitions(mindset = Mindsets::ASSISTANT.name, tainted: false) = Mindsets.inside(mindset).definitions(tainted:)

    def allowed?(name, mindset, tainted: false) = Mindsets.inside(mindset).allowed?(name, tainted:)

    # context[:before]: id of the oldest turn the model can already see. The
    # history tools only return what lies before it.
    # context[:speaker]: who sent the message being answered (edit_heartbeat
    # and create_task note it). context[:mindset] / [:origin] / [:tell] / [:job_id] /
    # [:message_id]: the job; a tool outside definitions(mindset) is
    # refused, and some only work in chat (from_family?). context[:tainted]:
    # untrusted material came into the job (Mindsets). context[:session]:
    # the session the job runs in (join_previous_session).
    def call(name, args, context = {})
      name = OLD_NAMES.fetch(name, name)
      args = JSON.parse(args) if args.is_a?(String)
      args ||= {}
      return "Error: unknown tool #{name}" unless DEFINITIONS.any? { _1.dig(:function, :name) == name }
      return "Error: #{name} cannot be used now" unless allowed?(name, context[:mindset] || Mindsets::ASSISTANT.name, tainted: context[:tainted])
      case name
      when "read_history" then read_history(args["before_id"], args["n"], before: context[:before])
      when "search_history" then search_history(args["query"].to_s, before: context[:before])
      when "edit_heartbeat" then edit_heartbeat(args["add"], args["remove"], context)
      when "create_task" then create_task(args, context)
      when "cancel_task" then cancel_task(args["id"], context)
      when "status" then status
      when "join_previous_session" then join_previous_session(context)
      when "propose_mindset" then propose_mindset(args, context)
      when "propose_toolset" then propose_toolset(args["definition"], context)
      when "find_practices" then find_practices(args["need"].to_s)
      when "follow_practice" then follow_practice(args["name"].to_s.strip, context)
      when "request_credential" then request_credential(args["name"].to_s.strip, context)
      end
    rescue JSON::ParserError
      "Error: the arguments cannot be read as JSON"
    end

    def status
      Status.new(db: @db, documents: @documents, task_desk: @task_desk, heartbeat_items: @heartbeat_items, mindsets: @mindsets,
                 credentials: @credentials, toolsets: @toolsets).text
    end

    # Whether the job answers a family message (context[:message_id]; a
    # call without a job counts as one): only then may the schedules,
    # mindsets and credentials be changed. A heartbeat or a task whose time
    # has come must not rewrite what wakes it.
    def self.from_family?(context) = context.fetch(:message_id, 1).to_i.positive?

    def read_history(before_id, n, before: nil)
      cap = before || NO_LIMIT
      id = [before_id.to_s[/\d+/]&.to_i || cap, cap].min
      n = (n.to_s[/\d+/]&.to_i || HISTORY_DEFAULT_TURNS).clamp(1, HISTORY_MAX_TURNS)
      turns = @db.history_turns(before: id, limit: n)
      return "There is no conversation before this." if turns.empty?
      first = turns.first.first["id"]
      rest = @db.turns_summary(before: first)[:count]
      head = "(#{turns.size} exchanges before ##{id}"
      head += rest.positive? ? "; #{rest} more before these)" : "; nothing before these)"
      truncate([head, *turns.flatten.map { format_message(_1) }].join("\n"), @history_max_chars)
    end

    def search_history(query, before: nil)
      terms = query.split(/[\s　、,]+/).reject(&:empty?).uniq.first(MAX_SEARCH_TERMS)
      return "Error: query is empty" if terms.empty?
      hits = @db.search_messages(terms, before: before || NO_LIMIT, limit: SEARCH_MAX_HITS)
      return "No earlier conversation containing \"#{query}\" was found." if hits.empty?
      lines = hits.map { format_message(_1, max: SEARCH_HIT_CHARS) }
      truncate(["Found #{hits.size} for \"#{query}\" (best match first, then newest first)", *lines].join("\n"), @history_max_chars)
    end

    # "#12 2026-12-01(Tue) 14:03 Emma: ..." — speaker, time and ID on every message.
    def format_message(m, max: nil)
      who = m["role"] == "assistant" ? (@assistant_name || "Assistant") : (m["speaker_name"] || m["speaker"] || "User")
      text = m["content"].to_s
      text = truncate(text, max) if max
      "##{m["id"]} #{Agent.stamp(m["created_at"])} #{who}: #{text}"
    end

    # Only from a family message: a heartbeat must not rewrite its own
    # checklist. Each added item notes who asked, so the heartbeat knows whom
    # it concerns.
    def edit_heartbeat(add, remove, context = {})
      return "Error: the heartbeat is not available" unless @heartbeat_items
      add = add.to_s.strip
      remove = remove.to_s[/\d+/]&.to_i
      return NOTHING_TO_EDIT if add.empty? && !remove
      return "Error: the checklist can be changed only when replying to the user" unless self.class.from_family?(context)
      done = []
      done << "Removed: #{@heartbeat_items.remove(remove)}" if remove
      unless add.empty?
        add = "#{add} (requested by #{context[:speaker]})" if context[:speaker] && !context[:speaker].empty?
        done << "Added: #{@heartbeat_items.add(add)}"
      end
      done << RENUMBERED if remove
      done.join("\n")
    rescue ArgumentError => e
      "Error: #{e.message}"
    end

    NOTHING_TO_EDIT = "Error: give add or remove (see the list and numbers with status)"
    RENUMBERED = "(The numbers have changed. To remove more, check the numbers again with status.)"

    # Chat jobs only: other jobs are sessions of their own (Sessions). The
    # definition is offered to them too, refused here, so that every
    # untainted job sends the same tool list (prompt cache).
    def join_previous_session(context = {})
      return "Error: sessions are not available" unless @sessions
      return "Error: only available when replying in chat" unless self.class.from_family?(context)
      prev = @sessions.join_previous(context[:session])
      return "Error: there is no previous session to join (only the session just before can be joined, and only once). Read earlier conversation with read_history / search_history" unless prev
      "Joined the previous session (from #{Agent.stamp(prev["started_at"])}). Its conversation is visible from now on."
    end

    def create_task(args, context = {})
      return "Error: tasks are not available" unless @task_desk
      kind = args["kind"].to_s.strip
      kind = "research" if kind.empty?
      return "Error: kind must be research or todo" unless Tasks::KINDS.key?(kind)
      if context[:job_id] && @db.tasks_for_job(context[:job_id]) >= MAX_TASKS_PER_JOB
        return "Error: at most #{MAX_TASKS_PER_JOB} tasks can be created in one reply"
      end
      kind == "todo" ? todo_task(args, context) : research_task(args, context)
    end

    # Only from a family message, like edit_heartbeat: a heartbeat or a
    # task's job must not schedule what wakes it.
    # Cancels a scheduled task (Tasks); the family sees it in status.
    def cancel_task(id, context = {})
      return "Error: tasks are not available" unless @task_desk
      return "Error: a task can be cancelled only when replying to the user" unless self.class.from_family?(context)
      id = id.to_s[/\d+/]&.to_i or return "Error: give the task's id (see status)"
      "Cancelled: #{Tasks.describe_scheduled(@task_desk.cancel(id))}"
    rescue ArgumentError => e
      "Error: #{e.message}"
    end

    # A todo task, scheduled for `at` (TaskDesk#schedule). Only from a
    # family message (see cancel_task).
    def todo_task(args, context)
      return "Error: a todo task can be created only when replying to the user" unless self.class.from_family?(context)
      %w[question queries urls].each { return "Error: #{_1} is for research; a todo task takes text, at and repeat" if args.key?(_1) }
      task = @task_desk.schedule(text: args["text"], at: args["at"], repeat: args["repeat"], origin: context[:origin] || "chat",
                                 requested_by: context[:speaker].to_s.empty? ? nil : context[:speaker], origin_job_id: context[:job_id])
      "Scheduled: #{Tasks.describe_scheduled(task)}"
    rescue ArgumentError => e
      "Error: #{e.message}"
    end

    # An external research task. The desk cleanses it before anything
    # leaves; the reply says what went out, or why nothing did. urls: only
    # ones a family member wrote in the message being answered or in the
    # visible window (url_sources); only a chat job answers a family
    # message, so the others may give none.
    def research_task(args, context)
      %w[text at repeat].each { return "Error: #{_1} is for todo; research runs now and takes question, queries and urls" if args.key?(_1) }
      question = args["question"].to_s.gsub(/\s+/, " ").strip
      return "Error: question is empty" if question.empty?
      return "Error: question can be at most #{MAX_QUESTION_CHARS} characters" if question.length > MAX_QUESTION_CHARS
      queries = list_arg(args["queries"]).map { _1.gsub(/\s+/, " ").strip }.reject(&:empty?).uniq
      return "Error: queries can have at most #{MAX_QUERIES} entries" if queries.size > MAX_QUERIES
      urls = list_arg(args["urls"]).map(&:strip).reject(&:empty?)
      sources = url_sources(urls, context)
      return sources if sources.is_a?(String)
      origin = context[:origin] || "chat"
      task = @task_desk.research(
        { "question" => question, "queries" => queries, "urls" => sources.keys },
        origin: origin, origin_job_id: context[:job_id], requested_by: context[:speaker].to_s.empty? ? nil : context[:speaker],
        reply_to: origin == "chat" ? context[:message_id] : nil, url_sources: sources,
        # A job told only when there is something to tell asks for research told the same way.
        tell: context[:tell] == "tell_if" ? "tell_if" : "tell",
      )
      if task["status"] == "blocked"
        "This cannot be researched because it contains something that must not go outside (#{task["blocked_reason"]}). " \
          "Tell the user it could not be researched because it contained something that must not go outside."
      else
        "Created research task ##{task["id"]}. What went outside:\n#{Tasks.describe(task["content"])}\n" \
          "The result does not come back here; it will be reported separately later. Tell the user briefly that you will look into it."
      end
    end
    private :todo_task, :research_task

    # Only from a family message, like edit_heartbeat. Writes a proposal; it
    # does nothing until a family member approves it (Mindsets::Store).
    def propose_mindset(args, context = {})
      return "Error: mindsets are not available" unless @mindsets
      return "Error: a mindset can be proposed only when replying to the user" unless self.class.from_family?(context)
      minutes = args["timeout_minutes"].to_s[/\A\s*\d+\s*\z/]&.to_i
      steps = args["max_tool_steps"].to_s[/\A\s*\d+\s*\z/]&.to_i
      llm = args["llm"].to_s.strip
      toolsets = list_arg(args["toolsets"]).map(&:strip).reject(&:empty?)
      m = @mindsets.propose(name: args["name"].to_s.strip, description: args["description"], prompt: args["prompt"],
                            toolsets: toolsets.empty? ? nil : toolsets, llm: llm.empty? ? nil : llm, max_tool_steps: steps, timeout_seconds: minutes && minutes * 60,
                            proposed_by: context[:speaker].to_s.empty? ? nil : context[:speaker])
      "Proposed mindset #{m.name} (#{m.side}; tools: #{m.tool_names.join(", ")}). " \
        "It cannot be used until a family member approves it in the app. Tell the user so."
    rescue ArgumentError => e
      "Error: #{e.message}"
    end

    # Only from a family message, like propose_mindset. Writes a proposal;
    # it does nothing until a family member approves it (HTTPToolset::Store).
    def propose_toolset(definition, context = {})
      return "Error: toolsets are not available" unless @toolsets
      return "Error: a toolset can be proposed only when replying to the user" unless self.class.from_family?(context)
      d = @toolsets.propose(definition.to_s, proposed_by: context[:speaker].to_s.empty? ? nil : context[:speaker])
      t = d.toolset
      "Proposed toolset #{d.name} (#{d.origin}; tools: #{d.tools.keys.join(", ")}; " \
        "#{t.private_input ? "touches the family's data" : "no family data"}; effect: #{t.effect}" \
        "#{"; the family's data may be sent there (egress internal)" if t.egress == :internal}" \
        "#{"; needs the credential #{d.slot.name}" if d.slot}). " \
        "It cannot be used until a family member approves it in the app; then a mindset can name it. Tell the user so."
    rescue HTTPToolset::Error => e
      "Error: #{e.message}"
    end

    # The practices that meet a need, and how far each is set up.
    def find_practices(need)
      found = Practices.search(need, @practices_dir)
      return "No practice matches \"#{need}\". A toolset can still be written with propose_toolset." if found.empty?
      lines = found.map { |p| "- #{p.name}: #{p.title} (#{walkthrough(p)&.summary || "not available"})" }
      "Practices for \"#{need}\" (set one up with follow_practice):\n#{lines.join("\n")}"
    end

    WAITING = { toolset: "a family member approves the toolset in the app", mindset: "a family member approves the mindset in the app",
                credential: "a family member enters it in the form in the chat" }.freeze

    # Only from a family message, like propose_toolset. Takes the next step
    # Mio can take; every step is a proposal or a form, so the family still
    # approves each.
    def follow_practice(name, context = {})
      return "Error: practices are not available" unless @toolsets && @mindsets
      return "Error: a practice can be followed only when replying to the user" unless self.class.from_family?(context)
      p = Practices.find(name, @practices_dir) or return "Error: there is no practice named #{name} (find_practices lists them)"
      step = walkthrough(p).next_step
      speaker = context[:speaker].to_s.empty? ? nil : context[:speaker]
      did = case step&.kind
            when :toolset
              @toolsets.propose(YAML.dump(p.definition), proposed_by: speaker)
              "Proposed the toolset #{step.target}."
            when :credential then request_credential(step.target, context)
            when :mindset then propose_practice_mindset(p, step.target, speaker)
            end
      wt = walkthrough(p)
      lines = wt.steps.map do |s|
        word = { done: "done", waiting: "waiting: #{WAITING[s.kind]}", next: "next", later: "later" }[s.state]
        "- #{s.text}: #{word}"
      end
      after = if wt.done? then "Everything is set up."
              elsif (w = wt.steps.find { _1.state == :waiting }) then "Now #{WAITING[w.kind]}; then follow_practice #{p.name} again."
              else "Call follow_practice #{p.name} again for the next step."
              end
      ["Practice #{p.name}: #{p.title}", *lines, ("Just now: #{did}" if did), after,
       "Guide for the family (tell them what they need of it):", p.guide].compact.join("\n")
    rescue HTTPToolset::Error, ArgumentError => e
      "Error: #{e.message}"
    end

    # Only from a family message, like edit_heartbeat: a tainted job never
    # gets it, so nothing from outside can make Mio ask for a key. What is
    # asked for, and where its value may go, is the slot's (Credentials).
    def request_credential(name, context = {})
      return "Error: credentials are not available" unless @credentials
      return "Error: a credential can be asked for only when replying to the user" unless self.class.from_family?(context)
      slot = @credentials.slot(name) or return "Error: there is no credential named #{name} (see status)"
      return "#{name} is already set. To replace it, a family member enters a new value in the app." if @credentials.usable?(name)
      @credentials.request(name, requested_by: context[:speaker].to_s.empty? ? nil : context[:speaker])
      msg = @db.add_message(role: "assistant", kind: "credential_request", credential: name, reply_to: context[:message_id],
                            content: "Credential needed: #{slot.purpose}. Enter it in this form in the app (not in the chat); " \
                                     "it is sent only to #{slot.origin}.")
      @hub&.publish("message", msg)
      "Put a form for #{name} in the chat. Its value is sent only to #{slot.origin}, and you will never see it. " \
        "Tell the user to enter it in the form, not in the chat."
    end

    private

    def walkthrough(practice)
      return nil unless @toolsets && @mindsets
      Practices::Walkthrough.new(practice, toolsets: @toolsets, credentials: @credentials, mindsets: @mindsets)
    end

    # The Mindset as it runs now (the preset, or the family's), with the
    # practice's toolsets added, as a proposal.
    def propose_practice_mindset(practice, name, speaker)
      base = @mindsets.effective(name) or raise ArgumentError, "the practice wants the mindset #{name}, which does not exist"
      add = practice.mindsets.find { _1["name"] == name }["add_toolsets"]
      @mindsets.propose(name:, description: base.description, prompt: base.prompt, toolsets: base.toolsets.map(&:name) | add,
                        llm: base.llm, max_tool_steps: base.max_tool_steps, timeout_seconds: base.timeout_seconds, proposed_by: speaker)
      "Proposed the mindset #{name} with #{add.join(", ")} added."
    end

    # {normalized url => id of the family message it was pasted in}, or an
    # error. Looked for only in the message being answered and the visible
    # window (context[:before] up to it).
    def url_sources(urls, context)
      return {} if urls.empty?
      answering = context[:message_id].to_i
      if answering <= 0 || !self.class.from_family?(context)
        return "Error: urls cannot be given here (there is no user message being answered)"
      end
      sources = urls.to_h { [URLs.normalize(_1) || _1, @db.url_source(_1, message_id: answering, from: context[:before] || answering)] }
      bad = sources.select { |_, id| id.nil? }.keys
      return sources if bad.empty?
      "Error: urls may only hold URLs the user pasted in the message being answered or in the visible conversation (#{bad.join(" ")})"
    end

    def truncate(text, max) = text.length > max ? "#{text[0, max]}\n…(rest omitted)" : text

    # An array argument, also accepted as a JSON string or a single string.
    def list_arg(value)
      value = (JSON.parse(value) rescue value) if value.is_a?(String) && value.strip.start_with?("[")
      Array(value).map(&:to_s)
    end
  end
end
