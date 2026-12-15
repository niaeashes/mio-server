module Mio
  # Chooses the Mindset a task's job runs with, when it starts (Worker),
  # among the candidates the code gives: the family's active Mindsets that
  # do not touch the family's data, and the stand-in. Every other job names
  # its own (the chat: Mindsets::CHAT; the check: Mindsets::CHECK).
  #
  # choose: picks among the candidates (mindsets/router.md). It may only
  # pick one of them, and they already passed every check. Whatever it
  # picks, the job can do no more than that Mindset allows; a wrong pick
  # costs quality, not a boundary. An answer that names no candidate, or a
  # failed call, leaves the first (the default). With one candidate it asks
  # nothing.
  class Router
    # llm: an endpoint, or a callable giving the one for a Mindset (its own,
    # else agent.llm). mindsets: a Mindsets::Store, whose router (if the
    # family replaced the preset) is used.
    def initialize(llm:, mindsets: nil, logger: nil)
      @llm = llm
      @mindsets = mindsets
      @logger = logger
    end

    def mindset = @mindsets&.effective("router") || Mindsets::ROUTER

    # task: {question, urls}. candidates: [Mindset], the default first.
    # Returns one of them; with one only, asks nothing.
    def choose(task, candidates)
      return candidates.first if candidates.size <= 1
      router = mindset
      llm = @llm.respond_to?(:chat) ? @llm : @llm.call(router)
      names = candidates.map(&:name)
      list = candidates.map { "- #{_1.name}: #{_1.description}" }.join("\n")
      messages = [{ "role" => "system", "content" => router.prompt },
                  { "role" => "user", "content" => "#{Tasks.lines(task).join("\n")}\n\n# Candidates\n#{list}" }]
      res = Inferences.with(stage: "route") { llm.chat(messages: messages, tools: nil, think: false) }
      text = OpenAICompatible.strip_thinking(res.dig("message", "content").to_s)
      name = text.scan(/[a-z][a-z0-9-]*/).find { names.include?(_1) }
      @logger&.info("route: #{name || "(no candidate named; #{names.first})"} among #{names.join(", ")}")
      candidates.find { _1.name == name } || candidates.first
    rescue StandardError => e
      @logger&.warn("route failed (#{e.class}: #{e.message}); #{candidates.first.name}")
      candidates.first
    end
  end
end
