require "json"
require_relative "urls"

module Mio
  # The tools offered to the inside model (the one that holds the family's
  # data, and the jobs of tasks). Nothing here talks to the Web: that is
  # WebTools, which only a task's Mindset has; the chat hands work to it
  # with create_task.
  # Each returns plain text for a "tool" message.
  class Tools
    DEFINITIONS = [
      {
        type: "function",
        function: {
          name: "create_task",
          description: "Registers a task: something to be done outside the home, such as looking something up on the Web. " \
                       "Its result does not come back here; it arrives later as an event. " \
                       "The task is sent outside, so write it in sentences that make sense without the conversation, " \
                       "and leave out anything that could identify the user (names, addresses, school names, workplaces, contact details, etc.) and the user's private circumstances. " \
                       "Do not use it for what you can answer from your own knowledge.",
          parameters: {
            type: "object",
            properties: {
              question: { type: "string", description: "What the task is to find out or do. One sentence that makes sense without the conversation. Use absolute dates. Examples: \"Weather forecast for Tokyo on December 14, 2026\", \"Typical length of elementary school winter break\"" },
              urls: { type: "array", items: { type: "string" }, description: "URLs the user pasted in the message being answered or in the visible conversation that need reading (optional)" },
            },
          },
        },
      },
      {
        type: "function",
        function: {
          name: "status",
          description: "Shows the current state in one go (read only): how many jobs are running, queued and failed in the last 24 hours, " \
                       "tasks (in progress, and those finished in the last 24 hours), how many checked documents there are, " \
                       "mindsets, toolsets (with the credential each uses) and how many credentials are set. " \
                       "Use it before saying whether a task is registered, under way or finished.",
          parameters: { type: "object", properties: {} },
        },
      },
      {
        type: "function",
        function: {
          name: "fetch_events",
          description: "Fetches what has happened in the house since it was last fetched (a task finished and its result was checked, a credential was entered, and the like), " \
                       "as a JSON list; [] when nothing has. Events are also fetched for you when they happen.",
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
          name: "write_document",
          description: "Writes the task's result as a document, as your input says. It is checked before the family sees it. " \
                       "Calling it again replaces what you wrote.",
          parameters: {
            type: "object",
            properties: {
              markdown: { type: "string", description: "The document in Markdown: a title line starting with \"# \", then \"## Conclusion\", then the rest" },
              sources: { type: "array", items: { type: "string" }, description: "The URLs you used (1-5)" },
            },
            required: %w[markdown],
          },
        },
      },
      {
        type: "function",
        function: {
          name: "judge_document",
          description: "Gives your judgement on the document you were given to check: checked (plain information) or quarantine (unsafe).",
          parameters: {
            type: "object",
            properties: { verdict: { type: "string", enum: %w[checked quarantine], description: "checked or quarantine" } },
            required: %w[verdict],
          },
        },
      },
      {
        type: "function",
        function: {
          name: "request_credential",
          description: "Asks the family to enter a credential (an API key or the like) that a tool needs. A form appears in the chat; " \
                       "the value goes from the app straight to the server, only ever to the place it is for, and you never see it. " \
                       "Use it when the user asks, or when status shows a toolset whose credential is not set. " \
                       "Never ask the user to write a key or password in the chat.",
          parameters: {
            type: "object",
            properties: {
              name: { type: "string", description: "Which credential (status shows it on each toolset that uses one)" },
            },
            required: %w[name],
          },
        },
      },
    ].freeze

    STATUS = {
      "read_history" => "Rereading earlier conversation", "search_history" => "Searching earlier conversation",
      "create_task" => "Registering a task", "status" => "Checking the records",
      "join_previous_session" => "Recalling earlier conversation", "propose_mindset" => "Writing a proposal",
      "request_credential" => "Asking for a key", "propose_toolset" => "Writing a proposal",
      "find_practices" => "Looking for a way to set it up", "follow_practice" => "Setting it up",
      "fetch_events" => "Checking what happened", "write_document" => "Writing the result",
      "judge_document" => "Checking a result",
    }.freeze

    MAX_QUESTION_CHARS = 200
    MAX_TASKS_PER_JOB = 3

    HISTORY_DEFAULT_TURNS = 10
    HISTORY_MAX_TURNS = 20
    SEARCH_MAX_HITS = 10
    SEARCH_HIT_CHARS = 300
    MAX_SEARCH_TERMS = 5
    NO_LIMIT = 2**62 # "before" when there is no visible window (tests, direct calls)

    # history_max_chars caps what read_history / search_history return.
    # task_desk: a TaskDesk, for create_task.
    # documents: a Documents, for status.
    # sessions: a Sessions, for join_previous_session.
    # mindsets: a Mindsets::Store, for propose_mindset, create_task and status.
    # credentials: a Credentials::Store, for request_credential and status
    # (the form in the chat is the call's record: the app draws it).
    # toolsets: an HTTPToolset::Store, for propose_toolset and status.
    # practices_dir: where the practices are (Practices).
    def initialize(db:, assistant_name: nil, history_max_chars: 3000, task_desk: nil,
                   documents: nil, sessions: nil, mindsets: nil, credentials: nil, toolsets: nil,
                   practices_dir: Practices::DIR)
      @db = db
      @practices_dir = practices_dir
      @toolsets = toolsets
      @mindsets = mindsets
      @credentials = credentials
      @sessions = sessions
      @task_desk = task_desk
      @documents = documents
      @assistant_name = assistant_name
      @history_max_chars = history_max_chars
    end

    # The tools a job with this Mindset (or the built-in one of this name)
    # may use, narrowed by taint. A job started from untrusted input is
    # tainted from the start: it may look, but may not change anything nor
    # start another task (no chains of tasks).
    def definitions(mindset = Mindsets::ASSISTANT, tainted: false) = self.class.mindset(mindset).definitions(tainted:)

    def allowed?(name, mindset, tainted: false) = self.class.mindset(mindset).allowed?(name, tainted:)

    def self.mindset(m) = m.is_a?(Mindsets::Mindset) ? m : (Mindsets.built_in(m) or raise ArgumentError, "mindset #{m} is unknown")

    # context[:before]: id of the oldest record the model can already see.
    # The history tools only return what lies before it.
    # context[:speaker]: who sent the family message being answered
    # (create_task notes it). context[:mindset] / [:origin] / [:job_id]: the
    # job; a tool outside definitions(mindset) is refused.
    # context[:message_id]: the family message (record id) being answered;
    # 0 when the job answers none (an event, a job's input), and then some
    # tools are refused (from_family?). context[:tainted]: untrusted
    # material came into the job (Mindsets). context[:session]: the session
    # the job runs in (join_previous_session, fetch_events).
    # context[:input_at]: when the input being answered came (create_task's
    # limit is per reply).
    def call(name, args, context = {})
      args = JSON.parse(args) if args.is_a?(String)
      args ||= {}
      return "Error: unknown tool #{name}" unless DEFINITIONS.any? { _1.dig(:function, :name) == name }
      return "Error: #{name} cannot be used now" unless allowed?(name, context[:mindset] || Mindsets::ASSISTANT, tainted: context[:tainted])
      case name
      when "read_history" then read_history(args["before_id"], args["n"], before: context[:before])
      when "search_history" then search_history(args["query"].to_s, before: context[:before])
      when "create_task" then create_task(args, context)
      when "status" then status
      when "fetch_events" then fetch_events(context)
      when "join_previous_session" then join_previous_session(context)
      when "propose_mindset" then propose_mindset(args, context)
      when "propose_toolset" then propose_toolset(args["definition"], context)
      when "find_practices" then find_practices(args["need"].to_s)
      when "follow_practice" then follow_practice(args["name"].to_s.strip, context)
      when "request_credential" then request_credential(args["name"].to_s.strip, context)
      when "write_document" then write_document(args, context)
      when "judge_document" then judge_document(args, context)
      end
    rescue JSON::ParserError
      "Error: the arguments cannot be read as JSON"
    end

    # A task's result: a note (WebTools.note: only URLs the job could open)
    # in unchecked/, kept as the task's document. context[:task_id]: the
    # job's task; [:web_state]: what it could open.
    def write_document(args, context)
      task = context[:task_id] && @db.task(context[:task_id])
      return "Error: this job has no task to write a result for" unless task && @documents
      return "Error: this task's result is already being checked" if context[:document]
      note = WebTools.note(args["markdown"].to_s, sources: list_arg(args["sources"]), question: Tasks.question(task),
                                                  state: context[:web_state] || WebTools.state)
      name = @documents.write(task_id: task["id"], question: Tasks.question(task), markdown: note["markdown"], sources: note["sources"])
      @db.set_task_document(task["id"], name)
      "Written (#{note["markdown"].length} characters#{", sources: #{note["sources"].join(" ")}" unless note["sources"].empty?}). " \
        "It is checked before the family sees it. If it is complete, you are done."
    rescue ArgumentError => e
      "Error: #{e.message}"
    end

    # The check of a task's result: the document it was given
    # (context[:document]) goes to checked/ or quarantine/.
    def judge_document(args, context)
      name = context[:document] or return "Error: this job has no document to judge"
      verdict = args["verdict"].to_s.strip.downcase
      return "Error: verdict must be checked or quarantine" unless %w[checked quarantine].include?(verdict)
      return "Error: the document is no longer waiting for its check" unless @documents&.locate(name) == "unchecked"
      @documents.move(name, verdict)
      "Judged #{verdict}."
    end

    def status
      Status.new(db: @db, documents: @documents, mindsets: @mindsets, credentials: @credentials, toolsets: @toolsets).text
    end

    # Whether the job answers a family message (context[:message_id]; a
    # call without a job counts as one): only then may mindsets and
    # credentials be changed.
    def self.from_family?(context) = context.fetch(:message_id, 1).to_i.positive?

    # The events not fetched yet, delivered to the chat's session (the chat
    # only: the Mindset gives no other job the tool).
    def fetch_events(context)
      return "Error: events are only for the chat" unless context[:session]
      self.class.events_text(@db.take_events(context[:session]))
    end

    # Events as the model reads them: a JSON list, [] when none.
    def self.events_text(events)
      JSON.generate(events.map { { "event" => _1["id"], "at" => Agent.stamp(_1["created_at"]), "kind" => _1["kind"] }.merge(_1["body"]) })
    end

    # n exchanges: from the n-th last family message before the cap on,
    # with what was said after each.
    def read_history(before_id, n, before: nil)
      cap = before || NO_LIMIT
      id = [before_id.to_s[/\d+/]&.to_i || cap, cap].min
      n = (n.to_s[/\d+/]&.to_i || HISTORY_DEFAULT_TURNS).clamp(1, HISTORY_MAX_TURNS)
      said = @db.said_records(before: id, limit: n)
      return "There is no conversation before this." if said.empty?
      count = said.count { _1["role"] == "user" }
      rest = @db.said_summary(before: said.first["id"])[:count]
      head = "(#{count} exchanges before ##{id}"
      head += rest.positive? ? "; #{rest} more before these)" : "; nothing before these)"
      truncate([head, *said.map { format_message(_1) }].join("\n"), @history_max_chars)
    end

    def search_history(query, before: nil)
      terms = query.split(/[\s　、,]+/).reject(&:empty?).uniq.first(MAX_SEARCH_TERMS)
      return "Error: query is empty" if terms.empty?
      hits = @db.search_records(terms, before: before || NO_LIMIT, limit: SEARCH_MAX_HITS)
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

    # The chat only: other jobs are sessions of their own (Sessions). The
    # definition is offered to the assistant too, refused here, so that
    # every untainted job of it sends the same tool list.
    def join_previous_session(context = {})
      return "Error: sessions are not available" unless @sessions
      return "Error: only available when replying in chat" unless self.class.from_family?(context)
      prev = @sessions.join_previous(context[:session])
      return "Error: there is no previous session to join (only the session just before can be joined, and only once). Read earlier conversation with read_history / search_history" unless prev
      "Joined the previous session (from #{Agent.stamp(prev["started_at"])}). Its conversation is visible from now on."
    end

    def create_task(args, context = {})
      return "Error: tasks are not available" unless @task_desk
      # Per reply: since the input being answered came (a long-lived chat
      # answers many).
      if context[:job_id] && @db.tasks_since(context[:job_id], context[:input_at] || "") >= MAX_TASKS_PER_JOB
        return "Error: at most #{MAX_TASKS_PER_JOB} tasks can be created in one reply"
      end
      external_task(args, context)
    end

    # An external task. The desk cleanses it before anything leaves; the
    # reply says what went out, or why nothing did. urls: only ones a family
    # member wrote in the message being answered or in the visible window
    # (url_sources); only a chat job answers a family message, so the
    # others may give none.
    def external_task(args, context)
      question = args["question"].to_s.gsub(/\s+/, " ").strip
      return "Error: question is empty" if question.empty?
      return "Error: question can be at most #{MAX_QUESTION_CHARS} characters" if question.length > MAX_QUESTION_CHARS
      urls = list_arg(args["urls"]).map(&:strip).reject(&:empty?)
      sources = url_sources(urls, context)
      return sources if sources.is_a?(String)
      origin = context[:origin] || "chat"
      task = @task_desk.create(
        { "question" => question, "urls" => sources.keys },
        origin: origin, origin_job_id: context[:job_id], requested_by: context[:speaker].to_s.empty? ? nil : context[:speaker],
        reply_to: context[:message_id].to_i.positive? ? context[:message_id] : nil, url_sources: sources,
      )
      if task["status"] == "blocked"
        "This task cannot be sent out because it contains something that must not go outside (#{task["blocked_reason"]}). " \
          "Tell the user it could not be done because it contained something that must not go outside."
      else
        "Created task ##{task["id"]}. What went outside:\n#{Tasks.describe(task["content"])}\n" \
          "The result does not come back here; it comes later as an event. Tell the user briefly that it is under way."
      end
    end
    private :external_task

    # Only from a family message. Writes a proposal; it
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

    # Only from a family message, like propose_mindset: a tainted job never
    # gets it, so nothing from outside can make Mio ask for a key. What is
    # asked for, and where its value may go, is the slot's (Credentials).
    def request_credential(name, context = {})
      return "Error: credentials are not available" unless @credentials
      return "Error: a credential can be asked for only when replying to the user" unless self.class.from_family?(context)
      slot = @credentials.slot(name) or return unknown_credential(name)
      return "#{name} is already set. To replace it, a family member enters a new value in the app." if @credentials.usable?(name)
      @credentials.request(name, requested_by: context[:speaker].to_s.empty? ? nil : context[:speaker])
      "Put a form for #{name} in the chat. Its value is sent only to #{slot.origin}, and you will never see it. " \
        "Tell the user to enter it in the form, not in the chat."
    end

    private

    def walkthrough(practice)
      return nil unless @toolsets && @mindsets
      Practices::Walkthrough.new(practice, toolsets: @toolsets, credentials: @credentials, mindsets: @mindsets)
    end

    # The Mindset as it runs now (the preset, or the family's), with the
    # practice's toolsets added, as a proposal; one that does not exist yet
    # as the practice writes it.
    def propose_practice_mindset(practice, name, speaker)
      want = practice.mindsets.find { _1["name"] == name }
      add = want["add_toolsets"]
      if (base = @mindsets.effective(name))
        @mindsets.propose(name:, description: base.description, prompt: base.prompt, toolsets: base.toolsets.map(&:name) | add,
                          llm: base.llm, max_tool_steps: base.max_tool_steps, timeout_seconds: base.timeout_seconds, proposed_by: speaker)
        return "Proposed the mindset #{name} with #{add.join(", ")} added."
      end
      raise ArgumentError, "the practice wants the mindset #{name}, which does not exist" if want["prompt"].to_s.empty?
      @mindsets.propose(name:, description: want["description"], prompt: want["prompt"], toolsets: want["toolsets"] | add,
                        proposed_by: speaker)
      "Proposed the new mindset #{name} (#{(want["toolsets"] | add).join(", ")})."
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

    # The names request_credential takes, so a wrong one can be put right.
    def unknown_credential(name)
      names = @credentials.slots.map(&:name).sort
      return "Error: there is no credential named #{name}; no active toolset needs one" if names.empty?
      "Error: there is no credential named #{name}. The names it takes: #{names.join(", ")}"
    end

    # An array argument, also accepted as a JSON string or a single string.
    def list_arg(value)
      value = (JSON.parse(value) rescue value) if value.is_a?(String) && value.strip.start_with?("[")
      Array(value).map(&:to_s)
    end
  end
end
