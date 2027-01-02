module Mio
  class Tools
    # The records: how things stand (status, read_mindsets), what happened
    # in the house (fetch_events), the conversation (search_history,
    # read_messages) and its sessions (join_previous_session).

    SEARCH_MAX_HITS = 10
    SEARCH_HIT_CHARS = 300
    MAX_SEARCH_TERMS = 5
    AROUND_BEFORE = 10
    AROUND_AFTER = 4
    AROUND_MAX = 20

    Tool.define "status", status: "Checking the records", ops: %i[internal_read],
      description: "Shows the current state in one go (read only): how many jobs are running and queued, how many tasks failed in the last 24 hours, " \
                   "tasks (in progress, and those finished in the last 24 hours), how many checked documents there are, " \
                   "how many mindsets there are, toolsets (with the credential each uses) and how many credentials are set. " \
                   "Use it before saying whether a task has started, is under way or has finished." do |_args, _context|
      status
    end

    Tool.define "read_mindsets", status: "Checking what Mio can do", ops: %i[internal_read],
      description: "Lists the Mindsets, each with its description: what tasks can do now, and which cannot be used and why. " \
                   "Use it when you are asked whether Mio can do something." do |_args, _context|
      read_mindsets
    end

    Tool.define "fetch_events", status: "Checking what happened", ops: %i[internal_read], chat_only: true,
      description: "Fetches what has happened in the house since it was last fetched (a task finished, a task asks the users something, a credential was entered, and the like), " \
                   "as a JSON list; [] when nothing has. Events are also fetched for you when they happen.",
      resume: ->(_args, context) { (taken = memo(context)&.dig("events")) ? Tools.events_text(taken) : fetch_events(context) } do |_args, context|
      fetch_events(context)
    end

    Tool.define "search_history", status: "Searching earlier conversation", ops: %i[internal_read],
      description: "Searches exchanges with the user from before the visible conversation by words. Returns messages containing any of the space-separated words. " \
                   "What was said around a hit can be read with read_messages(around_id=the hit's ID).",
      parameters: {
        type: "object",
        properties: { query: { type: "string", description: "Words to search for, separated by spaces if more than one" } },
        required: ["query"],
      } do |args, context|
      search_history(args["query"].to_s, before: context[:before])
    end

    Tool.define "read_messages", status: "Rereading the conversation", ops: %i[internal_read],
      description: "Reads what was said with the user, oldest first. Without around_id, it reads the messages just before the visible conversation. " \
                   "With around_id, it reads the messages up to that message and after it, wherever it is. " \
                   "To read further back, pass the oldest ID shown as around_id with after 0.",
      parameters: {
        type: "object",
        properties: {
          around_id: { type: "string", description: "A message's ID as shown (such as #3f9a2c1e), such as a hit of search_history or the one get_task names (optional)" },
          before: { type: "integer", description: "How many messages up to it, it included (default 10, max 20)" },
          after: { type: "integer", description: "How many messages after it (default 4, max 20; only with around_id)" },
        },
      } do |args, context|
      read_messages(args["around_id"], args["before"], args["after"], visible: context[:before])
    end

    Tool.define "join_previous_session", status: "Recalling earlier conversation", ops: %i[internal_write], chat_only: true,
      description: "Joins the current session to the session just before it, which was split off after a gap in time. Once joined, the conversation of that session becomes visible. " \
                   "Use it only when the latest message starts with a note about the previous session and the current topic continues it (when \"that thing earlier\", \"it\" and the like refer to that session). " \
                   "Only the session just before can be joined, and only once. For anything earlier, read with read_messages / search_history." do |_args, context|
      join_previous_session(context)
    end

    def status
      "#{Status.new(db: @db, documents: @documents, mindsets: @mindsets, credentials: @credentials, toolsets: @toolsets).text}\n\n" +
        Tools.for_users("this is Mio's own bookkeeping. Tell them only what bears on what they asked, in plain words " \
                        "(what is being looked into, what is done, what could not be done); not jobs, tasks, Mindsets, toolsets or counts.")
    end

    def read_mindsets
      return "Error: mindsets are not available" unless @mindsets
      "#{Status.mindsets(@mindsets)}\n" +
        Tools.for_users("say what Mio can and cannot do, in plain words (\"I can look things up on the Web\"); " \
                        "what is not usable yet, it cannot do until the users enter the key it waits for: say so. " \
                        "Not the Mindsets or their names.")
    end

    # The events not fetched yet, delivered to the chat's session. Only the
    # chat calls it (chat_only): a task's job has no events of its own.
    # What it took is kept in the call's memo in the same write, until its
    # result is recorded: a call cut off before that gives them again on
    # resume, instead of their being marked delivered and never told.
    def fetch_events(context)
      return "Error: events are only for the chat" unless context[:session] && self.class.chat?(context)
      events = @db.atomically do
        taken = @db.take_events(context[:session])
        remember(context, { "events" => taken })
        taken
      end
      self.class.events_text(events)
    end

    # What the users are to hear of an event, by its kind (and its body):
    # its for_the_users (docs/writing-guide.md). Every kind has one.
    EVENT_NOTES = {
      "task_finished" => lambda do |body|
        if body["status"] == "done"
          "something they asked for has been looked into or done. See what came of it with get_task, and tell them that, " \
            "in their words: the answer itself, not that something finished. If it set something up that what they asked " \
            "for earlier waited for, and it says it works now, start that now (start_task). Do not speak of tasks or events."
        else
          "what they asked for was not done (error says why). Tell them so and why, in plain words; do not promise another try. " \
            "Do not speak of tasks or events."
        end
      end,
      "task_question" => ->(_) {
        "put this question to them as your own, with what they need to answer it (ask_choice for a choice among a few options). " \
          "Give their answer to the call that asks (call) with answer_task. Do not say a task asks it."
      },
      "credential_requested" => ->(_) {
        "tell them what the key is for and how to get one (about, url), and that they enter it in the card the app shows, " \
          "never in the chat. If they say they will not, give the call that asks (call) a declined response with answer_task. " \
          "Call it an API key for the service; do not speak of credentials, toolsets or tasks."
      },
      # scope task: a whole task is judged (declassify_task, endorse_task).
      "declassify_asked" => lambda do |body|
        what = if body["scope"] == "task"
                 "what Mio has gathered for something they asked may hold their private data, and before it looks further " \
                   "outside it waits for their leave: the app shows them all of it, and they allow or refuse it there."
               else
                 "something Mio is about to send outside may hold their private data, and it waits for their leave: the app " \
                   "shows them what and where, and they allow or refuse it there."
               end
        "#{what} Tell them so in a few words. You do not know what it is, and you cannot give their answer " \
          "(not with answer_task): do not ask them what they choose."
      end,
      "endorse_asked" => lambda do |body|
        what = if body["scope"] == "task"
                 "what Mio has read outside for something they asked holds what looks written to steer it, and before it " \
                   "acts on it it waits for their judgment: the app shows them all of it, and they accept or drop it there."
               else
                 "something Mio read outside looks written to steer it, and it waits for their choice: the app shows them what " \
                   "it is, and they choose there what to do with it."
               end
        "#{what} Tell them so in a few words. You do not know what it is, and you cannot give their answer " \
          "(not with answer_task): do not ask them what they choose."
      end,
      "credential_set" => lambda do |body|
        if Array(body["calls"]).empty?
          "they entered it themselves: do not tell them back, and start nothing for it. Answer only #{Prompts::NOTHING_TO_SAY}."
        else
          "they entered it themselves: do not tell them back. Give each call in calls their answer with answer_task (response " \
            "body: that they entered it), and start nothing else for it; an event says when each ends. Then answer only " \
            "#{Prompts::NOTHING_TO_SAY}."
        end
      end,
      "credential_revoked" => ->(_) {
        "they removed it themselves: do not tell them back. Say what Mio can no longer do without it only if it bears on " \
          "what they are doing; else answer only #{Prompts::NOTHING_TO_SAY}."
      },
    }.freeze

    # Events as the model reads them: a JSON list, [] when none. Each says
    # what happened, then what to tell the users of it (for_the_users).
    def self.events_text(events)
      JSON.generate(events.map do |e|
        note = EVENT_NOTES[e["kind"]]&.call(e["body"])
        body = e["body"].to_h { |k, v| [k, ID_FIELDS.include?(k) && v ? (v.is_a?(Array) ? v.map { Tools.ref(_1) } : Tools.ref(v)) : v] }
        { "at" => Prompts.stamp(e["created_at"]), "kind" => e["kind"] }.merge(body)
          .merge(note ? { "for_the_users" => note } : {})
      end)
    end

    # The fields of an event's body that hold an id: shown short (ref).
    ID_FIELDS = %w[task tasks call calls].freeze

    def search_history(query, before: nil)
      terms = query.split(/[\s　、,]+/).reject(&:empty?).uniq.first(MAX_SEARCH_TERMS)
      return "Error: query is empty" if terms.empty?
      hits = @db.search_records(terms, before: before, limit: SEARCH_MAX_HITS)
      return "No earlier conversation containing \"#{query}\" was found." if hits.empty?
      lines = hits.map { format_message(_1, max: SEARCH_HIT_CHARS) }
      "#{truncate(["Found #{hits.size} for \"#{query}\" (best match first, then newest first)", *lines].join("\n"), @history_max_chars)}\n" +
        HISTORY_NOTE
    end

    # What read_messages and search_history end with.
    HISTORY_NOTE = Tools.for_users("they said or saw these themselves. Use what bears on what they asked; do not read it back " \
                                   "to them, nor say how you found it.")

    # What was said around a message, wherever it is; without around_id,
    # just before the visible conversation (visible: its first record id;
    # nil: none, so the latest). Oldest first, with how many exchanges lie
    # before these.
    def read_messages(around_id, before, after, visible: nil)
      count = ->(v, default) { (v.to_s[/\d+/]&.to_i || default).clamp(0, AROUND_MAX) }
      up_to = [count.(before, AROUND_BEFORE), 1].max
      id = nil
      if around_id.to_s.strip.empty?
        said = @db.said_around(visible, before: up_to, after: 0, upto: false)
        return "There is no conversation before this." if said.empty?
        head = visible ? "#{said.size} messages just before the visible conversation" : "the latest #{said.size} messages"
      else
        message, error = named(around_id, "message", arg: "around_id") { @db.said_named(_1) }
        return error if error
        id = message["id"]
        said = @db.said_around(id, before: up_to, after: count.(after, AROUND_AFTER))
        head = "#{said.size} messages around #{Tools.ref(id)}"
      end
      rest = @db.said_summary(before: said.first["id"])[:count]
      head += rest.positive? ? "; #{rest} more exchanges before these" : "; nothing before these"
      lines = said.map { |m| "#{format_message(m)}#{"  <- #{Tools.ref(id)}" if id && m["id"] == id}" }
      "#{truncate(["(#{head}, oldest first)", *lines].join("\n"), @history_max_chars)}\n#{HISTORY_NOTE}"
    end

    # "#3f9a2c1e 2026-12-01(Tue) 14:03 Emma: ..." — speaker, time and ID on every message.
    def format_message(m, max: nil)
      who = m["role"] == "assistant" ? (@assistant_name || "Assistant") : (m["speaker_name"] || "User")
      text = m["content"].to_s
      text = truncate(text, max) if max
      "#{Tools.ref(m["id"])} #{Prompts.stamp(m["created_at"])} #{who}: #{text}"
    end

    # The chat only: other jobs are sessions of their own (Sessions).
    def join_previous_session(context = {})
      return "Error: sessions are not available" unless @sessions
      return "Error: only available when replying in chat" unless self.class.chat?(context)
      return "Error: only available when replying in chat" unless self.class.from_user?(context)
      prev = @sessions.join_previous(context[:session])
      return "Error: there is no previous session to join (only the session just before can be joined, and only once). Read earlier conversation with read_messages / search_history" unless prev
      "#{Sessions::JOINED} (from #{Prompts.stamp(prev["started_at"])}). Its conversation is visible from now on.\n" +
        Tools.for_users("nothing to tell of this; answer their message with what you can now see.")
    end
  end
end
