require "securerandom"

module Mio
  # Chooses the Mindset a job runs with, when it starts (Worker): every job
  # but the chat, which is named where it is made (Chats). The candidates
  # are the Store's Mindsets that pass the checks; the router itself is
  # built in (mindsets/router.md) and never one of them. It runs as that
  # Mindset, like any call to a model (Inferences).
  #
  # choose: picks among the candidates, or none. It may only pick one of
  # them, and they already passed every check. Whatever it picks, the job
  # can do no more than that Mindset allows; a wrong pick costs quality,
  # not a boundary. No candidate fits, an answer that names none of them,
  # or a failed call: no Mindset, and the job is not run.
  #
  # When none fits, the router looks among the recipes with its tools
  # (read_recipe) for one that would set Mio up to do it, and proposes it:
  # the recipe is a fallback, never the router's first business. A recipe
  # it names that is not there is no proposal.
  class Router
    # What came of it: the Mindset chosen, or (none chosen) the recipe
    # proposed, or neither.
    Route = Data.define(:mindset, :recipe)
    NONE = Route.new(mindset: nil, recipe: nil)

    # Tool calls before it must answer.
    MAX_TOOL_STEPS = 4

    # llm: the endpoints (LLMs), or one endpoint taken as one that may be
    # given anything. tools: Tools, for the router's tools (without it, it
    # only picks). recipes: the recipes' directory.
    def initialize(llm:, tools: nil, recipes: Recipes::DIR, logger: nil)
      @llms = llm.respond_to?(:for) ? llm : LLMs.single(llm)
      @tools = tools
      @recipes = recipes
      @logger = logger
    end

    def mindset = Mindsets::ROUTER

    # task: {question, urls}. candidates: [Mindset]. holds: what the task
    # holds (its Attribute), which decides the endpoint it is sent to.
    # Returns a Route; none when no endpoint may be given it.
    def choose(task, candidates, holds: Flow::CHAT)
      return NONE if candidates.empty? && !@tools
      names = candidates.map(&:name)
      list = candidates.empty? ? "(none)" : candidates.map { "- #{_1.name}: #{_1.description}" }.join("\n")
      messages = [{ "role" => "system", "content" => mindset.prompt },
                  { "role" => "user", "content" => "#{Tasks.lines(task).join("\n")}\n\n# Candidates\n#{list}" }]
      text = converse(@llms.for(Flow.llm_kinds(holds)), messages)
      route = read(text, candidates)
      @logger&.info("route: #{route.mindset&.name || "none"} among #{names.join(", ")}#{"; recipe #{route.recipe.name}" if route.recipe}")
      route
    rescue StandardError => e
      @logger&.warn("route failed (#{e.class}: #{e.message})")
      NONE
    end

    private

    # Asks until it answers without a tool call; past MAX_TOOL_STEPS, it
    # is asked once more without tools. Its answer's text.
    def converse(llm, messages)
      defs = @tools ? mindset.definitions : []
      steps = 0
      loop do
        tools = defs.empty? || steps >= MAX_TOOL_STEPS ? nil : defs
        res = Inferences.with(stage: "route") { llm.chat(mindset: mindset, messages: messages, tools: tools, think: false) }
        msg = res["message"] || {}
        calls = tools ? Array(msg["tool_calls"]) : []
        return OpenAICompatible.strip_thinking(msg["content"].to_s) if calls.empty?
        # Prepared as the Agent's are (Tool.prepare), and sent back as prepared.
        calls, errors = calls.map { Tool.prepare(normalize(_1), mindset: mindset) }.transpose
        messages << { "role" => "assistant", "content" => msg["content"].to_s, "tool_calls" => calls }
        calls.zip(errors).each do |c, error|
          result = error || @tools.call(c.dig("function", "name"), c.dig("function", "arguments"), { mindset: mindset })
          messages << { "role" => "tool", "tool_call_id" => c["id"], "content" => result.to_s }
        end
        steps += 1
      end
    end

    # A candidate's name, else "none, recipe <name>" for a recipe that is
    # there.
    def read(text, candidates)
      by_name = candidates.to_h { [_1.name, _1] }
      mindset = by_name[text.scan(/[a-z][a-z0-9-]*/).find { by_name.key?(_1) }]
      return Route.new(mindset:, recipe: nil) if mindset
      name = text[/\brecipe\W+([a-z][a-z0-9-]*)/, 1]
      Route.new(mindset: nil, recipe: name && Recipes.get(name, @recipes))
    end

    def normalize(call)
      fn = call["function"] || {}
      args = fn["arguments"]
      args = OpenAICompatible.parse_arguments(args) unless args.is_a?(Hash)
      { "id" => call["id"] || "call_#{SecureRandom.hex(6)}", "type" => "function",
        "function" => { "name" => fn["name"].to_s, "arguments" => args } }
    end
  end
end
