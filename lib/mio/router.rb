module Mio
  # Chooses the Mindset a job runs with, when it starts (Worker): every job
  # but the chat, which is named where it is made (Chats). The candidates
  # are the Store's Mindsets that pass the checks; the router itself is
  # built in (mindsets/router.md) and never one of them.
  #
  # choose: picks among the candidates, or none. It may only pick one of
  # them, and they already passed every check. Whatever it picks, the job
  # can do no more than that Mindset allows; a wrong pick costs quality,
  # not a boundary. No candidate, an answer that names none of them, or a
  # failed call: nil, and the job is not run.
  class Router
    # llm: an endpoint, or a callable giving the one for a Mindset (its own,
    # else agent.llm).
    def initialize(llm:, logger: nil)
      @llm = llm
      @logger = logger
    end

    def mindset = Mindsets::ROUTER

    # task: {question, urls}. candidates: [Mindset]. Returns one of them, or nil.
    def choose(task, candidates)
      return nil if candidates.empty?
      llm = @llm.respond_to?(:chat) ? @llm : @llm.call(mindset)
      names = candidates.map(&:name)
      list = candidates.map { "- #{_1.name}: #{_1.description}" }.join("\n")
      messages = [{ "role" => "system", "content" => mindset.prompt },
                  { "role" => "user", "content" => "#{Tasks.lines(task).join("\n")}\n\n# Candidates\n#{list}" }]
      res = Inferences.with(stage: "route") { llm.chat(mindset: mindset, messages: messages, tools: nil, think: false) }
      text = OpenAICompatible.strip_thinking(res.dig("message", "content").to_s)
      name = text.scan(/[a-z][a-z0-9-]*/).find { names.include?(_1) }
      @logger&.info("route: #{name || "none"} among #{names.join(", ")}")
      candidates.find { _1.name == name }
    rescue StandardError => e
      @logger&.warn("route failed (#{e.class}: #{e.message})")
      nil
    end
  end
end
