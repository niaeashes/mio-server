require "yaml"
require_relative "prompts"
require_relative "flow"

module Mio
  # What a job may use.
  #
  # A Toolset is a group of tools, by name, that a Mindset file names. A
  # built-in tool says what it does itself (Tool); a tool of the user's
  # HTTP and MCP toolsets does what its toolset's file says (ops).
  #
  # A Mindset is a prompt and the toolsets a job runs with; a job is one run
  # of one Mindset (jobs.mindset). What a task's call may do is not the
  # Mindset's to say: it is authorized as it is made, by what the task has
  # done (Flow, Agent).
  #
  # No model is ever called but as a Mindset: a job's, or a built-in one
  # (the chat, the router). Whatever a model is asked to do, there is a
  # Mindset that says what it sees and what it may use; a call that names
  # none is refused (Inferences::Meter).
  #
  # Two are built in and named where they are used: chat (the user's
  # chat) and router (chooses the Mindset of every other job). They are
  # never changed nor removed, and never chosen. Every other Mindset is a
  # file in the Store, all alike (assistant is only the one there from the
  # start).
  module Mindsets
    # definitions: what the model sees of its tools, and ops: what a call
    # of any of them does (Flow); both for a toolset whose tools are not
    # built in (built-in ones are Tools). credentials: the names of the
    # Credentials::Slot it uses.
    Toolset = Data.define(:name, :tools, :credentials, :definitions, :ops) do
      def initialize(name:, tools:, credentials: [], definitions: [], ops: [])
        super(name:, tools: tools.freeze, credentials: credentials.freeze, definitions: definitions.freeze, ops: Flow.check!(ops).freeze)
      end
    end

    # prompt: what the Mindset is to do, in the frame the Agent builds around
    # it; nil: nothing of its own.
    # llm: a name in mio.yml's llms; max_tool_steps, timeout_seconds: limits
    # of one job. nil: agent.llm, agent.max_tool_steps, no time limit.
    Mindset = Data.define(:name, :prompt, :toolsets, :llm, :max_tool_steps, :timeout_seconds, :description) do
      def initialize(name:, toolsets:, prompt: nil, llm: nil, max_tool_steps: nil, timeout_seconds: nil, description: nil)
        super(name:, prompt:, toolsets: toolsets.freeze, llm:, max_tool_steps:, timeout_seconds:, description:)
      end

      # The toolset a tool belongs to here, or nil.
      def toolset(name) = toolsets.find { _1.tools.include?(name) }

      # Its tools' names, in the order the toolsets list them.
      def tool_names = toolsets.flat_map(&:tools)

      # The definitions to send: built-in ones in catalog order, then the
      # toolsets' own.
      def definitions
        names = tool_names
        (Mindsets.catalog + toolsets.flat_map(&:definitions)).uniq { _1.dig(:function, :name) }
                                                             .select { names.include?(_1.dig(:function, :name)) }
      end

      def allowed?(name) = tool_names.include?(name)

      # What a call of one of its tools with these arguments does (Flow);
      # nil for a tool it does not have. context: as Tool#ops_for.
      def ops_for(name, args = {}, context = {})
        return nil unless allowed?(name)
        tool = Tool.find(name)
        tool ? tool.ops_for(args.is_a?(Hash) ? args : {}, context) : toolset(name).ops
      end

      # Every operation its tools may do.
      def may = tool_names.flat_map { Tool.find(_1)&.may || toolset(_1).ops }.uniq
    end

    # Every built-in tool definition, in the order they are sent.
    def self.catalog = Tool.all.map(&:definition)

    # The records: how things stand, and the conversation.
    RECORDS = Toolset.new(name: "records", tools: %w[status read_mindsets search_history read_messages])
    # What happened in the house since (Chats#post_event); only the chat
    # fetches them.
    EVENTS = Toolset.new(name: "events", tools: %w[fetch_events])
    # Moves the job into the session before (Sessions).
    SESSION = Toolset.new(name: "session", tools: %w[join_previous_session])
    # Registers a task, shows one and what came of it, and gives one the
    # users' answer to what it asked them.
    TASKS = Toolset.new(name: "tasks", tools: %w[create_task get_task answer_task])
    # Asks the user for a credential: the chat tells them (an event), and
    # they enter the value in the app. No model ever sees it (Credentials).
    VAULT = Toolset.new(name: "vault", tools: %w[request_credential])
    # A task's job asks the users something, and waits for their answer
    # (the chat puts it to them: Tools#ask_user).
    ASK = Toolset.new(name: "ask", tools: %w[ask_user])
    # Reads the recipes (Recipes): what Mio can be set up to do, and how.
    RECIPES = Toolset.new(name: "recipes", tools: %w[read_recipe])
    # Saves toolsets and Mindsets, as a recipe says: how Mio comes to do
    # what it could not.
    MINDSET = Toolset.new(name: "mindset", tools: %w[save_toolset save_mindset])
    # Talks to the users in the middle of the chat's turn (the answer at
    # its end is the other way): a message (reply), or options to choose
    # from, waited on (ask_choice).
    REPLY = Toolset.new(name: "reply", tools: %w[reply ask_choice])
    # Skills: how to handle a situation, read when one fits (Skills).
    SKILLS = Toolset.new(name: "skills", tools: %w[load_skill])
    # Reads a page in a throwaway container (Fetcher). Anything else the
    # outside uses (web search too) is an HTTP toolset the user approved.
    FETCH = Toolset.new(name: "fetch", tools: %w[web_fetch])

    # Every built-in toolset (an HTTP toolset may not take their names). A
    # Mindset file may name any of them: a tool that works only in some
    # jobs refuses in the others (Tools.chat?).
    TOOLSETS = [RECORDS, EVENTS, SESSION, TASKS, VAULT, ASK, RECIPES, MINDSET, REPLY, SKILLS, FETCH].freeze

    # {name => Toolset}, for looking them up by the names a Mindset file gives.
    def self.by_name(toolsets = TOOLSETS) = toolsets.to_h { [_1.name, _1] }

    # The built-in Mindsets' files (mindsets/*.md), and the Mindsets the
    # Store starts with (mindsets/defaults/*.md).
    DIR = File.expand_path("../../mindsets", __dir__)
    DEFAULTS_DIR = File.join(DIR, "defaults")

    # [meta, prompt] of a Mindset file: YAML front matter, then the prompt.
    def self.read_file(path)
      text = File.read(path, encoding: "UTF-8").scrub.delete_prefix("﻿")
      m = text.match(/\A---\r?\n(.*?)^---[ \t]*\r?\n?/m)
      meta = m && (YAML.safe_load(m[1], permitted_classes: [], aliases: false) rescue nil)
      return [{}, text.strip] unless meta.is_a?(Hash)
      [meta.transform_keys(&:to_s), m.post_match.strip]
    end

    def self.shipped(name)
      meta, prompt = read_file(File.join(DIR, "#{name}.md"))
      Mindset.new(name:, prompt:, description: meta["description"], toolsets: Array(meta["toolsets"]).map { by_name.fetch(_1) },
                  llm: meta["llm"], max_tool_steps: meta["max_tool_steps"], timeout_seconds: meta["timeout_seconds"])
    end

    # The user's chat (Chats): one job that lives on, taking in user
    # messages and events. Only what a reply needs: answer at once, register
    # and check tasks, hear what happened, find its way in the conversation
    # (the sessions, the history).
    CHAT_PROMPT = <<~MD
      # This conversation
      - You are in the chat with the users. Each user message is from one of them.
      - What you write is sent to them as it is, in the chat: your answer, what you send with reply, and also what you write alongside a tool call. Nothing else reaches them: not your thinking, not your tool calls or their results. Whatever they need to know goes in what you write.
      - What happened in the house (a task finished, a credential was asked for, a user entered or revoked a credential) comes as the result of fetch_events: facts you fetched, not messages from the user. Tell the user what is worth telling. An event that is not worth telling: answer only #{Prompts::NOTHING_TO_SAY}, and nothing is sent.
      - Here you can: answer right away; tell them something and go on working (reply); have them choose among options (ask_choice); register a task with create_task; check how tasks and the rest stand with status; see what Mio can do with read_mindsets; read earlier conversation with read_messages / search_history; join the session before with join_previous_session.
      - Skills (load_skill) say how to handle some situations: when one fits, read it and follow it before you answer.
      - When an event says a task finished: see what came of it with get_task, read the conversation it was asked in with read_messages (around the message get_task names), and then tell the user, in the light of both, what they need to know.
      - When an event says a task failed: tell the user it failed and why. Do not promise to try again or to look for another way: you do only what you call a tool for, now.
      - When an event says a task asks the users something (task_question): put the question to them, with what they need to answer it (with ask_choice when it is a choice among a few options). When they have answered, give their answer to the task with answer_task, as they said it. If they will not answer, or want the task stopped, give answer_task with cancel.
      - When an event asks for a credential: tell the user what it is for and how to get one (its about), with its url, and that they enter it in the card the app shows. If you need to know why it was asked for, the event names its task: read it with get_task. Never ask them to write a key in the chat.
      - When an event says a credential was entered: if something the user asked for was waiting for it, carry it out now, in this turn (create_task), and let them know; how it goes is known only when it finishes. Nothing is carried out by saying it will be.
      - Anything else cannot be done from here. Say so; do not pretend to have done it.
    MD
    CHAT = Mindset.new(name: "chat", toolsets: [RECORDS, EVENTS, SESSION, TASKS, REPLY, SKILLS], prompt: CHAT_PROMPT.strip,
                       description: "Replies to the user in the chat")
    # Chooses the Mindset of every job but the chat (Router).
    ROUTER = shipped("router")

    BUILT_IN = [CHAT, ROUTER].freeze

    # A built-in Mindset by name, or nil.
    def self.built_in(name) = BUILT_IN.find { _1.name == name.to_s }
  end
end
