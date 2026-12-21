require "yaml"
require_relative "prompts"
require_relative "flow"

module Mio
  # What a job may use.
  #
  # A Mindset is a prompt, the built-in tools it has (by name: Tool), and
  # the user's HTTP and MCP toolsets it has (Toolset), a job runs with; a
  # job is one run of one Mindset (Jobs; a task's is tasks.mindset). What a task's call may do
  # is not the Mindset's to say: it is authorized as it is made, by what the
  # task has done (Flow, Agent).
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
    # One of the user's HTTP and MCP toolsets, as a Mindset has it: its
    # tools, what the model sees of them (definitions) and what a call of
    # any of them does (ops, Flow), as its file says. credentials: the
    # names of the Credentials::Slot it uses.
    Toolset = Data.define(:name, :tools, :credentials, :definitions, :ops) do
      def initialize(name:, tools:, credentials: [], definitions: [], ops: [])
        super(name:, tools: tools.freeze, credentials: credentials.freeze, definitions: definitions.freeze, ops: Flow.check!(ops).freeze)
      end

      # One of its tools as a Tool (Tools.toolset_tool), or nil.
      def tool(name) = tools.include?(name) ? Tools.toolset_tool(self, name) : nil
    end

    # prompt: what the Mindset is to do, in the frame the Agent builds around
    # it; nil: nothing of its own.
    # tools: the built-in tools it has, by name. toolsets: the user's
    # toolsets it has (Toolset).
    # max_tool_steps, timeout_seconds: limits of one job. nil:
    # agent.max_tool_steps, no time limit. The endpoint a job infers with is
    # not the Mindset's (LLMs).
    Mindset = Data.define(:name, :prompt, :tools, :toolsets, :max_tool_steps, :timeout_seconds, :description) do
      def initialize(name:, tools: [], toolsets: [], prompt: nil, max_tool_steps: nil, timeout_seconds: nil, description: nil)
        unknown = tools - Tool.names
        raise ArgumentError, "tools: #{unknown.join(", ")} are not built-in tools" unless unknown.empty?
        super(name:, prompt:, tools: tools.uniq.freeze, toolsets: toolsets.freeze, max_tool_steps:, timeout_seconds:, description:)
      end

      # The toolset a tool of the user's belongs to here, or nil.
      def toolset(name) = toolsets.find { _1.tools.include?(name) }

      # Its tools' names: the built-in ones, then the toolsets'.
      def tool_names = tools + toolsets.flat_map(&:tools)

      # The definitions to send: built-in ones in catalog order, then the
      # toolsets' own.
      def definitions
        Mindsets.catalog.select { tools.include?(_1.dig(:function, :name)) } + toolsets.flat_map(&:definitions)
      end

      def allowed?(name) = tool_names.include?(name)

      # One of its tools (Tool): a built-in one, or a toolset's; nil for a
      # tool it does not have.
      def tool(name)
        return Tool.find(name) if tools.include?(name)
        toolset(name)&.tool(name)
      end

      # What a call of one of its tools with these arguments does (Flow);
      # nil for a tool it does not have. context: as Tool#ops_for.
      def ops_for(name, args = {}, context = {}) = tool(name)&.ops_for(args.is_a?(Hash) ? args : {}, context)

      # Every operation its tools may do.
      def may = (tools.flat_map { Tool.find(_1).may } + toolsets.flat_map(&:ops)).uniq
    end

    # Every built-in tool definition, in the order they are sent.
    def self.catalog = Tool.all.map(&:definition)

    # The built-in tools a Mindset file may name: all but the chat's own,
    # and those every task's job has anyway (Tools::TASK_TOOLS).
    def self.definable_tools = Tool.all.reject(&:chat_only).map(&:name) - Tools::TASK_TOOLS

    # The Mindset as a task's job runs with it: with Tools::TASK_TOOLS.
    def self.for_task(m) = Mindset.new(**m.to_h, tools: m.tools | Tools::TASK_TOOLS)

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
      Mindset.new(name:, prompt:, description: meta["description"], tools: Array(meta["tools"]),
                  max_tool_steps: meta["max_tool_steps"], timeout_seconds: meta["timeout_seconds"])
    end

    # The user's chat (Chats): one job that lives on, taking in user
    # messages and events. Only what a reply needs: answer at once, start
    # and check tasks, hear what happened, find its way in the conversation
    # (the sessions, the history).
    CHAT_PROMPT = <<~MD
      # This conversation
      - You are in the chat with the users. Each user message is from one of them.
      - What you write is sent to them as it is, in the chat: your answer, what you send with reply, and also what you write alongside a tool call. Nothing else reaches them: not your thinking, not your tool calls or their results. Whatever they need to know goes in what you write.
      - A tool result (and each event) may say what to tell the users of it and what not, after "#{Tools::FOR_USERS}" (in an event: for_the_users). Follow it. Task, event, Mindset, toolset and credential are words of how you work inside: never use them with the users. A result without it (an error in your call) is for you alone: put the call right, and tell them only if what they asked cannot be done.
      - What happened in the house (a task finished, a task asks the users something, a credential was asked for, a user entered or revoked a credential) comes as the result of fetch_events: facts you fetched, not messages from the user. Tell the user what is worth telling. An event that is not worth telling: answer only #{Prompts::NOTHING_TO_SAY}, and nothing is sent.
      - Here you can: answer right away; tell them something and go on working (reply); have them choose among options (ask_choice); start a task with start_task; check how tasks and the rest stand with status; see what Mio can do with read_mindsets; read earlier conversation with read_messages / search_history; join the session before with join_previous_session.
      - Skills (load_skill) say how to handle some situations: when one fits, read it and follow it before you answer.
      - When an event says a task finished: see what came of it with get_task, read the conversation it was asked in with read_messages (around the message get_task names), and then tell the user, in the light of both, what they need to know.
      - When an event says a task failed: tell the user it failed and why. Do not promise to try again or to look for another way: you do only what you call a tool for, now.
      - When an event says a task asks the users something (task_question; what it asks is in asks_the_users): put the question to them, with what they need to answer it (with ask_choice when it is a choice among a few options). When they have answered, give their answer to the task with answer_task, as they said it. If they will not answer, or want the task stopped, give answer_task a response that is declined.
      - When an event asks for a credential: tell the user what it is for and how to get one (its about), with its url, and that they enter it in the card the app shows. If you need to know why it was asked for, the event names its task: read it with get_task. Never ask them to write a key in the chat.
      - When an event says a credential was entered: give each task that asked for it (its tasks) their answer with answer_task, that they entered it; start nothing else for it. The setup tries the key and goes on, and an event says when it finishes. If they say they will not enter a key asked for, give that task a declined response with answer_task.
      - When an event says a task that set something up finished, and something the user asked for earlier waited for it: if what came of it says it works now, carry that out now, in this turn (start_task), and let them know; how it goes is known only when it finishes. Nothing is carried out by saying it will be.
      - What waits for a key the users have not entered cannot be done yet: read_mindsets shows what is not usable yet and what it waits for, and status shows whether each key is set. Until status shows the key set, do not start a task that needs it, even when a user says they entered it: tell them it is not there yet, and that you will carry it out once it is. Never say it works now before then.
      - Anything else cannot be done from here. Say so; do not pretend to have done it.
    MD
    CHAT = Mindset.new(name: "chat", prompt: CHAT_PROMPT.strip, description: "Replies to the user in the chat",
                       tools: %w[reply ask_choice fetch_events join_previous_session start_task get_task answer_task
                                 status read_mindsets search_history read_messages load_skill])
    # Chooses the Mindset of every job but the chat (Router).
    ROUTER = shipped("router")

    BUILT_IN = [CHAT, ROUTER].freeze

    # A built-in Mindset by name, or nil.
    def self.built_in(name) = BUILT_IN.find { _1.name == name.to_s }
  end
end
