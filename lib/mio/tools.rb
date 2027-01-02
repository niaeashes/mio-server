require "json"
require_relative "urls"
require_relative "recipes"
require_relative "skills"
require_relative "tool"

module Mio
  # The tools offered to the models: the chat's (the one that holds the
  # user's data) and the jobs of tasks'. Those that reach the Web
  # (tools/web.rb: web_fetch, the user's toolsets') only a task's Mindset
  # has; the chat hands work to them with start_task.
  # Each built-in tool is defined (Tool.define) with the code it runs, in
  # lib/mio/tools/; a toolset's is made from its file (toolset_tool). Each
  # returns plain text for a "tool" message.
  class Tools
    # What a tool gives when its call is to wait (for the users, say): no
    # result now. Its tool's resume says, whenever the job runs again,
    # whether it still waits (Tool). ask_choice / ask_user /
    # request_credential, a call held for the users' leave to send
    # something outside (declassify_hold), and one held for their choice on
    # what it took in (endorse_hold), wait for what the users do. What
    # they did is kept in the chat's records (their choice or leave; the
    # chat's answer_task for a task's question), and whatever kept it only
    # wakes the session that waits: the call's result is its resume's,
    # which may read more (a key in Secrets).
    AWAIT = Object.new.freeze

    # What the users gave in their app for a call (choice_answer,
    # declassify_answer, endorse_answer) that does not wait for it now: no
    # such call, it has its answer, or it asks something else.
    class NotWaiting < StandardError; end
    # A choice that is not one of the options the call gave.
    class NoOption < NotWaiting; end

    # A Response: what the users gave a call that waited for them, in one
    # form whatever gave it, so the waiting tool's resume reads it without
    # knowing who or what gave it. body: what they said, as text (with
    # declined, why); fields: values by name (an option chosen, say);
    # declined: they will not give what was asked. Which call it is for is
    # not in it: that is the giver's to say (answer_task's call, the call
    # whose button was pressed). It is read in one form by Records.response,
    # as a record keeps it; this is how a model is to give one (answer_task).
    RESPONSE_SCHEMA = {
      type: "object",
      properties: {
        body: { type: "string", description: "What they said, as they said it, with nothing added; with declined, why they did not answer" },
        fields: { type: "object", description: "Values by name, when what was asked has them (optional)" },
        declined: { type: "boolean", description: "They will not answer, or want it stopped (optional)" },
      },
    }.freeze

    # The labels of a result's second part (docs/writing-guide.md): what to
    # tell the users of it and what not. FOR_USERS in a result the chat
    # reads; IN_ANSWER in one only a task's job reads, whose final answer
    # the chat passes on.
    FOR_USERS = "For the users:"
    IN_ANSWER = "In your final answer:"

    def self.for_users(text) = "#{FOR_USERS} #{text}"

    def self.in_answer(text) = "#{IN_ANSWER} #{text}"

    # A result (a tool's, a toolset's, a page) longer than max, cut so the
    # job sees that there was more.
    CUT = "\n…(rest omitted)"

    def self.truncate(text, max) = text.length > max ? "#{text[0, max]}#{CUT}" : text

    # history_max_chars caps what read_messages / search_history return.
    # task_desk: a TaskDesk, for start_task.
    # documents: a Documents, for status.
    # sessions: a Sessions, for join_previous_session.
    # mindsets: a Mindsets::Store, for status and save_mindset.
    # credentials: a Credentials::Store, for request_credential and status.
    # chats: the user's chat (Chats), where request_credential posts its
    # event.
    # toolsets: an HTTPToolset::Store, for status and save_toolset.
    # recipes: the directory of the recipes (Recipes).
    # setup: a Setup, which checks toolsets and moves the Mindsets' status
    # (Mio.boot makes the one the App shares).
    # clients: the client of a toolset by its name (clients[name]:
    # HTTPToolset::Client / MCPToolset::Client, nil: none), for its tools:
    # a Hash, or a callable that makes it as the toolset is now.
    # fetcher: a Fetcher, for web_fetch.
    def initialize(db:, assistant_name: nil, history_max_chars: 3000, task_desk: nil, documents: nil, sessions: nil,
                   mindsets: nil, credentials: nil, chats: nil, toolsets: nil, recipes: Recipes::DIR, setup: nil,
                   clients: {}, fetcher: nil)
      @clients = clients
      @fetcher = fetcher
      @recipes = recipes
      @db = db
      @toolsets = toolsets
      @mindsets = mindsets
      @credentials = credentials
      @chats = chats
      @setup = setup
      @sessions = sessions
      @task_desk = task_desk
      @documents = documents
      @assistant_name = assistant_name
      @history_max_chars = history_max_chars
    end

    # The tools a job with this Mindset (or the built-in one of this name)
    # has. Whether a task's call may run is the Agent's to authorize (Flow).
    def definitions(mindset = Mindsets::CHAT) = self.class.mindset(mindset).definitions

    def allowed?(name, mindset) = self.class.mindset(mindset).allowed?(name)

    def self.mindset(m) = m.is_a?(Mindsets::Mindset) ? m : (Mindsets.built_in(m) or raise ArgumentError, "mindset #{m} is unknown")

    # context[:before]: id of the oldest record the model can already see.
    # search_history only finds what lies before it; read_messages without
    # around_id reads just before it.
    # context[:mindset]: the job's Mindset; a tool outside
    # definitions(mindset) is refused. context[:task_id]: the task the job
    # carries out (none: the chat). context[:call_id]: the tool call.
    # context[:message_id]: the user message (record id) being answered;
    # nil when the job answers none (an event, a job's input), and then
    # some tools are refused (from_user?). context[:session]: the session
    # the job runs in (join_previous_session, fetch_events, start_task).
    # context[:input_at]: when the input being answered came (start_task's
    # limit is per reply). The tool is given context[:tool], its own name
    # (for the audit: declassify_hold, endorse_hold).
    def call(name, args, context = {})
      args = JSON.parse(args) if args.is_a?(String)
      args ||= {}
      mindset = self.class.mindset(context[:mindset] || Mindsets::CHAT)
      tool = mindset.tool(name)
      return "Error: #{name} cannot be used now" if !tool && Tool.find(name)
      return "Error: unknown tool #{name}" unless tool&.handler
      instance_exec(args, context.merge(tool: name), &tool.handler)
    rescue JSON::ParserError
      "Error: the arguments cannot be read as JSON"
    end

    # What a call with no result comes to as its job runs again (Tool's
    # resume): its result, AWAIT, or nil (it was cut off: a tool without
    # resume, one the Mindset does not have). context: as call's, and
    # records (the session's), record_id (the call's record), since (the
    # record after which it began: Records.open_calls). What the users did
    # for it comes after since.
    def resume(name, args, context = {})
      tool = self.class.mindset(context[:mindset] || Mindsets::CHAT).tool(name)
      return nil unless tool&.resume
      instance_exec(args.is_a?(Hash) ? args : {}, context.merge(tool: name), &tool.resume)
    end

    # What the open call of this id asks the users for (Tool's request), as
    # their app is to show it: {"tool_call_id", "task" (the task whose job
    # made the call; nil: the chat's), "kind", and what its tool adds}, or
    # nil: no such call, it has its result, its task has ended (no one
    # answers it now), or its tool asks nothing (none now, or it has no
    # request). Only the tool reads the call: the server finds the tool by
    # the call's name.
    def request(call_id)
      call = @db.tool_call(call_id) or return nil
      task = @db.task_of_session(call["session_id"])
      return nil if task && DB::ENDED_TASK.include?(task["status"])
      records = @db.session_records([call["session_id"]])
      waiting = Records.waiting_call(records)
      return nil unless waiting && waiting["id"] == call["id"]
      request_of(waiting.merge("session_id" => call["session_id"]), records)
    end

    # The calls that ask the users for something now (one a session waits
    # on: Records.waiting_call), in the chat alive now and in the tasks not
    # ended yet: each {"tool_call_id", "task", "kind"} (what each asks is
    # read by its id: request).
    def requests
      waiting = Tasks.waiting_calls(@db).map { |_, call, records| [call, records] }
      if (chat = @chats&.current)
        records = @db.session_records([chat])
        call = Records.waiting_call(records)
        waiting.unshift([call.merge("session_id" => chat), records]) if call
      end
      waiting.filter_map { |call, records| request_of(call, records)&.slice("tool_call_id", "task", "kind") }
    end

    # Whether the job answers a user message (context[:message_id]; a
    # call without a job counts as one).
    def self.from_user?(context) = !context.key?(:message_id) || !context[:message_id].nil?

    # Whether the job is the chat's (context[:mindset]; a call without one
    # counts as the chat): its events and its sessions are only its own.
    def self.chat?(context) = mindset(context[:mindset] || Mindsets::CHAT).name == Mindsets::CHAT.name

    private

    # The call a session waits on (with record_id, since, session_id) as its tool's request gives
    # it (request), or nil. context: as resume's, without the Mindset (the
    # tool is found by name among the built-in ones, or else among the
    # tools of its task's Mindset: a toolset's).
    def request_of(call, records)
      name = call.dig("function", "name").to_s
      session = call["session_id"]
      task = @db.task_of_session(session)
      tool = Tool.find(name) || task_mindset(task)&.tool(name)
      return nil unless tool&.request
      context = { task_id: task&.dig("id"), session: session, call_id: call["id"], records: records,
                  record_id: call["record_id"], since: call["since"], tool: name }
      args = call.dig("function", "arguments")
      out = instance_exec(args.is_a?(Hash) ? args : {}, context, &tool.request)
      return nil unless out.is_a?(Hash)
      out = out.transform_keys(&:to_s)
      raise ArgumentError, "tool #{tool.name}: request gave no kind" if out["kind"].to_s.empty?
      { "tool_call_id" => call["id"], "task" => context[:task_id], "kind" => out["kind"].to_s }
        .merge(out.except("tool_call_id", "task", "kind"))
    end

    # The users' answer (a Response) to the call of this id, kept in the
    # chat (Chats#respond) only if, as it is kept, the call asks them this
    # (its request's kind): checked under the chat's lock, so a second
    # answer given at the same time is refused. The block, given the call
    # and what it asks, runs there too, before the answer is kept (it may
    # refuse with NotWaiting). Else NotWaiting, why.
    def answer_waiting(call_id, kind, response, why, speaker_name: nil, user_id: nil)
      raise NotWaiting, "the chat is not available" unless @chats
      call = @db.tool_call(call_id) or raise NotWaiting, why
      @chats.respond(call, response, speaker_name:, user_id:) do
        asked = request(call_id)
        raise NotWaiting, why unless asked&.dig("kind") == kind
        yield(call, asked) if block_given?
      end
    end

    # The Mindset the task runs with, or nil (none yet, or gone).
    def task_mindset(task)
      name = task&.dig("mindset").to_s
      return nil if name.empty?
      Mindsets.built_in(name) || @mindsets&.get(name)
    end

    # What this call's tool keeps for it (DB#tool_memo: a Hash), or nil:
    # nothing kept, or a call outside a job (no session or call id). It
    # lasts until the call has its result, and no model reads it: a tool
    # writes there what it did (before or after doing it) and what it holds
    # while it waits, so its resume can tell where the call stands.
    def memo(context)
      return nil unless context[:session] && context[:call_id]
      @db.tool_memo(context[:session], context[:call_id])
    end

    # Keeps data (a Hash) as this call's memo, in place of what was kept.
    def remember(context, data)
      return unless context[:session] && context[:call_id]
      @db.set_tool_memo(context[:session], context[:call_id], data)
    end

    # An id as a model is shown it: "#" and its short form (ID.short).
    def self.ref(id) = "##{ID.short(id)}"

    # What an id a model gave (ID.parse: short or full) names, looked up
    # with the block (DB#tasks_named, DB#said_named) among one kind
    # (what: "task"; arg: the argument it came in): [the row, nil], or [nil,
    # the error to give]. missing: the error when there is none, given the
    # id (default: there is none).
    def named(given, what, arg: what, missing: nil)
      id = ID.parse(given) or return [nil, "Error: #{arg} must be a #{what}'s ID as shown (such as #3f9a2c1e)"]
      rows = yield(id)
      return [nil, missing ? missing.(id) : "Error: there is no #{what} ##{id}"] if rows.empty?
      if rows.size > 1
        return [nil, "Error: ##{id} is the end of more than one #{what}'s ID (#{rows.map { _1["id"] }.join(", ")}); give the one you mean in full"]
      end
      [rows.first, nil]
    end

    def truncate(text, max) = self.class.truncate(text, max)

    # The task the job carries out, or nil (the chat, a call without a job).
    def task_of(context) = context[:task_id] && @db.task(context[:task_id])

    def list_arg(value) = self.class.list_arg(value)

    # An array argument, also accepted as a JSON string or a single string.
    def self.list_arg(value)
      value = (JSON.parse(value) rescue value) if value.is_a?(String) && value.strip.start_with?("[")
      Array(value).map(&:to_s)
    end
  end
end

# Each file defines its tools in the order they are sent.
require_relative "tools/conversation"
require_relative "tools/tasks"
require_relative "tools/records"
require_relative "tools/setup"
require_relative "tools/skills"
require_relative "tools/web"
require_relative "tools/declassify"
require_relative "tools/endorse"
