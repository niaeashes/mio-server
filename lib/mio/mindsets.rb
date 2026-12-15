require "yaml"
require_relative "prompts"

module Mio
  # What a job may use, and how its tools are narrowed while it runs.
  #
  # A Toolset is a group of tools with traits that the code knows for sure
  # (the built-in ones are written here; nothing is taken from a tool's own
  # description):
  #   egress:           where what is given to it goes, as confidentiality:
  #                     :none / :internal (a place the family's data may
  #                     go, as their own mailbox holds their mail already)
  #                     / :external (anywhere else)
  #   private_input:    touches the family's data
  #   untrusted_output: returns what came from outside (integrity: a
  #                     mailbox is internal for egress, yet its mail was
  #                     written by others)
  #   effect:           :read / :write (changes something of ours) /
  #                     :world (acts on the world outside)
  #   credentials:      the names of the Credentials::Slot it uses
  #   result:           its tools leave the job's result (write_document,
  #                     judge_document): usable however tainted, since what
  #                     a tainted job leaves is untrusted anyway (a document
  #                     waits in unchecked/ for its check)
  # create_task has no egress of its own: the task is the one way across,
  # cleansed by the TaskDesk (Tasks), and the outside sees only the task.
  #
  # A Mindset is a prompt and the toolsets a job runs with; a job is one run
  # of one Mindset (jobs.mindset) and follows it: the Mindset is the
  # boundary, not the job. Whether it may touch the family's data is not
  # declared; it follows from the traits.
  # - Static check (Mindset.new): private input, untrusted output and
  #   external egress together are refused.
  # - Taint (while a job runs): once untrusted material is in the context
  #   (untrusted_input, a job started from untrusted input such as a
  #   document to inspect, or a tool with untrusted_output was called),
  #   only :read tools stay, and in a mindset with private input only those
  #   without external egress.
  module Mindsets
    EGRESS = %i[none internal external].freeze
    EFFECTS = %i[read write world].freeze

    # definitions: what the model sees of its tools, for a toolset whose
    # tools are not built in (an HTTP toolset); built-in ones are in catalog.
    Toolset = Data.define(:name, :tools, :egress, :private_input, :untrusted_output, :effect, :credentials, :definitions, :result) do
      def initialize(name:, tools:, egress:, private_input:, untrusted_output:, effect:, credentials: [], definitions: [], result: false)
        raise ArgumentError, "egress: #{egress}" unless EGRESS.include?(egress)
        raise ArgumentError, "effect: #{effect}" unless EFFECTS.include?(effect)
        super(name:, tools: tools.freeze, egress:, private_input:, untrusted_output:, effect:, credentials: credentials.freeze,
              definitions: definitions.freeze, result:)
      end

      # Usable after taint, in a mindset with (or without) private input.
      def usable_tainted?(private_input) = result || (effect == :read && (!private_input || egress != :external))
    end

    # prompt: what the Mindset is to do, in the frame the Agent builds around
    # it; nil: nothing of its own.
    # untrusted_input: what the job starts from is untrusted (it is tainted
    # from the start).
    # llm: a name in mio.yml's llms; max_tool_steps, timeout_seconds: limits
    # of one job. nil: agent.llm, agent.max_tool_steps, no time limit.
    Mindset = Data.define(:name, :prompt, :toolsets, :untrusted_input, :llm, :max_tool_steps, :timeout_seconds, :description) do
      def initialize(name:, toolsets:, prompt: nil, untrusted_input: false, llm: nil, max_tool_steps: nil, timeout_seconds: nil,
                     description: nil)
        set = toolsets.freeze
        if set.any?(&:private_input) && (untrusted_input || set.any?(&:untrusted_output)) && set.any? { _1.egress == :external }
          raise ArgumentError, "mindset #{name}: private input, untrusted output and external egress together"
        end
        super(name:, prompt:, toolsets: set, untrusted_input:, llm:, max_tool_steps:, timeout_seconds:, description:)
      end

      def private_input? = toolsets.any?(&:private_input)

      # The side follows from the traits: inside when it touches family data.
      def side = private_input? ? "inside" : "outside"

      # The union of its toolsets' traits.
      def traits
        { "egress" => EGRESS[toolsets.map { EGRESS.index(_1.egress) }.max || 0].to_s,
          "private_input" => private_input?,
          "untrusted_output" => untrusted_input || toolsets.any?(&:untrusted_output),
          "effect" => EFFECTS[toolsets.map { EFFECTS.index(_1.effect) }.max || 0].to_s }
      end

      def tainted?(state_tainted = false) = untrusted_input || !!state_tainted

      # The toolset a tool belongs to here, or nil.
      def toolset(name) = toolsets.find { _1.tools.include?(name) }

      # Tool names usable now, in the order the toolsets list them.
      def tool_names(tainted: false)
        sets = tainted?(tainted) ? toolsets.select { _1.usable_tainted?(private_input?) } : toolsets
        sets.flat_map(&:tools)
      end

      # The definitions to send: built-in ones in catalog order, then the
      # toolsets' own.
      def definitions(tainted: false)
        names = tool_names(tainted:)
        (Mindsets.catalog + toolsets.flat_map(&:definitions)).uniq { _1.dig(:function, :name) }
                                                             .select { names.include?(_1.dig(:function, :name)) }
      end

      def allowed?(name, tainted: false) = tool_names(tainted:).include?(name)

      # Whether calling this tool taints the job.
      def taints?(name) = !!toolset(name)&.untrusted_output
    end

    # Every built-in tool definition, in the order they are sent.
    def self.catalog = Tools::DEFINITIONS + WebTools::TOOLS

    RECORDS = Toolset.new(name: "records", tools: %w[status read_history search_history],
                          egress: :none, private_input: true, untrusted_output: false, effect: :read)
    # What happened in the house since (Chats#post_event); only the chat
    # fetches them. They tell of checked results only.
    EVENTS = Toolset.new(name: "events", tools: %w[fetch_events],
                         egress: :none, private_input: true, untrusted_output: false, effect: :read)
    # Moves the job into the session before (Sessions).
    SESSION = Toolset.new(name: "session", tools: %w[join_previous_session],
                          egress: :none, private_input: true, untrusted_output: false, effect: :write)
    TASKS = Toolset.new(name: "tasks", tools: %w[create_task],
                        egress: :none, private_input: true, untrusted_output: false, effect: :write)
    # Writes a proposal only; a family member makes it active (Store,
    # HTTPToolset::Store). The practices are followed with the same tools.
    MINDSETS = Toolset.new(name: "mindsets", tools: %w[propose_mindset propose_toolset find_practices follow_practice],
                           egress: :none, private_input: false, untrusted_output: false, effect: :write)
    # Puts a form in the chat; the family enters the value in the app.
    CREDENTIALS = Toolset.new(name: "credentials", tools: %w[request_credential],
                              egress: :none, private_input: false, untrusted_output: false, effect: :write)
    # A task's result: written to unchecked/, where it waits for its check.
    # Every Mindset a task's job runs with is given it (Worker).
    DOCUMENT = Toolset.new(name: "document", tools: %w[write_document],
                           egress: :none, private_input: false, untrusted_output: false, effect: :write, result: true)
    # The check of a task's result: moves it to checked/ or quarantine/.
    JUDGE = Toolset.new(name: "judge", tools: %w[judge_document],
                        egress: :none, private_input: false, untrusted_output: false, effect: :write, result: true)
    # Reads a page in a throwaway container (Fetcher). Anything else the
    # outside uses (web search too) is an HTTP toolset the family approved.
    FETCH = Toolset.new(name: "fetch", tools: %w[web_fetch],
                        egress: :external, private_input: false, untrusted_output: true, effect: :read)

    # The built-in toolsets a Mindset file may be made of (the family's
    # approved HTTP toolsets besides). For now one runs only outside, as a
    # task: toolsets without family data.
    DEFINABLE = [FETCH].to_h { [_1.name, _1] }.freeze

    # Mindset files shipped with the server (mindsets/*.md): the same form
    # as the family's (Store), active without approval.
    DIR = File.expand_path("../../mindsets", __dir__)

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
      Mindset.new(name:, prompt:, description: meta["description"], toolsets: Array(meta["toolsets"]).map { DEFINABLE.fetch(_1) },
                  llm: meta["llm"], max_tool_steps: meta["max_tool_steps"], timeout_seconds: meta["timeout_seconds"])
    end

    # The family's chat (Chats): one job that lives on, taking in family
    # messages and events. Only what a reply needs: answer at once, register
    # and check tasks, hear what happened, find its way in the conversation
    # (the sessions, the history).
    CHAT_PROMPT = <<~MD
      # This conversation
      - You are in the family's chat. User messages are from family members.
      - Your final answer (what you write without calling a tool) is sent to them as it is, as your reply in the chat. Nothing else reaches them: not your thinking, not your tool calls or their results. Whatever they need to know goes in that answer.
      - What happened in the house (a task finished and its result was checked, a family member entered or revoked a credential) comes as the result of fetch_events: facts you fetched, not messages from the family. Tell the family what is worth telling. An event that is not worth telling: answer only #{Prompts::NOTHING_TO_SAY}, and nothing is sent.
      - Here you can: answer right away; register a task with create_task; check how tasks and the rest stand with status; read earlier conversation with read_history / search_history; join the session before with join_previous_session.
      - Anything else cannot be done from here. Say so; do not pretend to have done it.
    MD
    CHAT = Mindset.new(name: "chat", toolsets: [RECORDS, EVENTS, SESSION, TASKS], prompt: CHAT_PROMPT.strip,
                       description: "Replies to the family in the chat")
    # The simplest one that works: with the conversation as context. No job
    # is given it now. What only a reply to a family message may do
    # (propose a Mindset, ask for a credential), the tools refuse to the
    # other jobs (Tools.from_family?).
    ASSISTANT = Mindset.new(name: "assistant", toolsets: [RECORDS, SESSION, TASKS, MINDSETS, CREDENTIALS],
                            description: "Works with the conversation as context")
    # The check of a task's result (Worker): reads it, untrusted, and judges
    # it. No tool but the judgement; no family data.
    CHECK = Mindset.new(name: "check", toolsets: [JUDGE], untrusted_input: true,
                        prompt: "Check the document you are given, as its input says, and give your judgement with judge_document.",
                        description: "Checks a task's result before the family sees it")
    # A task's Mindset when none of the family's can carry it out (or there
    # is none): a stand-in that runs no model and no tool, and writes that it
    # could not be done (Worker). For now; one day it should propose the
    # Mindset the task needs instead.
    FAKE_OUTSIDE = Mindset.new(name: "fake-outside-assistant", toolsets: [],
                               description: "Stands in when no other Mindset can carry the task out: says it cannot be done yet")
    # Chooses the Mindset a job is handed to, when there is more than one (Router).
    ROUTER = shipped("router")

    BUILT_IN = [CHAT, ASSISTANT, CHECK, FAKE_OUTSIDE, ROUTER].freeze
    # Shipped Mindsets the family may replace with their own of the same name.
    PRESETS = [ROUTER].to_h { [_1.name, _1] }.freeze
    # Every built-in toolset (a family's may not take their names).
    TOOLSETS = [RECORDS, EVENTS, SESSION, TASKS, MINDSETS, CREDENTIALS, DOCUMENT, JUDGE, FETCH].freeze

    # A built-in Mindset by name, or nil.
    def self.built_in(name) = BUILT_IN.find { _1.name == name.to_s }
  end
end
