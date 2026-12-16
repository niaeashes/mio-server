require "json"
require_relative "urls"
require_relative "recipes"
require_relative "skills"
require_relative "tool"

module Mio
  # The tools offered to the inside model (the one that holds the user's
  # data, and the jobs of tasks). Nothing here talks to the Web: that is
  # WebTools, which only a task's Mindset has; the chat hands work to it
  # with create_task.
  # Each tool is defined (Tool.define) with the code it runs, in
  # lib/mio/tools/; it returns plain text for a "tool" message.
  class Tools
    # What ask_choice / ask_user give when their call is to wait for the
    # users: no result now; the result is their answer (Chats#choose,
    # answer_task).
    AWAIT = Object.new.freeze

    # history_max_chars caps what read_messages / search_history return.
    # task_desk: a TaskDesk, for create_task.
    # documents: a Documents, for status.
    # sessions: a Sessions, for join_previous_session.
    # mindsets: a Mindsets::Store, for status and save_mindset.
    # credentials: a Credentials::Store, for request_credential and status.
    # chats: the user's chat (Chats), where request_credential posts its
    # event.
    # toolsets: an HTTPToolset::Store, for status and save_toolset.
    # recipes: the directory of the recipes (Recipes).
    def initialize(db:, assistant_name: nil, history_max_chars: 3000, task_desk: nil, documents: nil, sessions: nil,
                   mindsets: nil, credentials: nil, chats: nil, toolsets: nil, recipes: Recipes::DIR)
      @recipes = recipes
      @db = db
      @toolsets = toolsets
      @mindsets = mindsets
      @credentials = credentials
      @chats = chats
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
    def definitions(mindset = Mindsets::CHAT, tainted: false) = self.class.mindset(mindset).definitions(tainted:)

    def allowed?(name, mindset, tainted: false) = self.class.mindset(mindset).allowed?(name, tainted:)

    def self.mindset(m) = m.is_a?(Mindsets::Mindset) ? m : (Mindsets.built_in(m) or raise ArgumentError, "mindset #{m} is unknown")

    # context[:before]: id of the oldest record the model can already see.
    # search_history only finds what lies before it; read_messages without
    # around_id reads just before it.
    # context[:speaker]: who sent the user message being answered
    # (create_task notes it). context[:mindset] / [:job_id]: the
    # job; a tool outside definitions(mindset) is refused.
    # context[:message_id]: the user message (record id) being answered;
    # 0 when the job answers none (an event, a job's input), and then some
    # tools are refused (from_user?). context[:tainted]: untrusted
    # material came into the job (Mindsets). context[:session]: the session
    # the job runs in (join_previous_session, fetch_events).
    # context[:input_at]: when the input being answered came (create_task's
    # limit is per reply).
    def call(name, args, context = {})
      args = JSON.parse(args) if args.is_a?(String)
      args ||= {}
      tool = Tool.find(name)
      return "Error: unknown tool #{name}" unless tool&.handler
      return "Error: #{name} cannot be used now" unless allowed?(name, context[:mindset] || Mindsets::CHAT, tainted: context[:tainted])
      instance_exec(args, context, &tool.handler)
    rescue JSON::ParserError
      "Error: the arguments cannot be read as JSON"
    end

    # Whether the job answers a user message (context[:message_id]; a
    # call without a job counts as one).
    def self.from_user?(context) = context.fetch(:message_id, 1).to_i.positive?

    # Whether the job is the chat's (context[:mindset]; a call without one
    # counts as the chat): its events and its sessions are only its own.
    def self.chat?(context) = mindset(context[:mindset] || Mindsets::CHAT).name == Mindsets::CHAT.name

    private

    def truncate(text, max) = text.length > max ? "#{text[0, max]}\n…(rest omitted)" : text

    # The task the job carries out, or nil (the chat, a call without a job).
    def task_of(context)
      job = context[:job_id] && @db.job(context[:job_id])
      id = job && DB.task_id(job["payload"])
      id && @db.task(id)
    end

    # An array argument, also accepted as a JSON string or a single string.
    def list_arg(value)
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
