module Mio
  # Hands out jobs: for each job, it chooses the Mindset the job goes to,
  # among the candidates the code gives. Nothing else decides a job's
  # Mindset, except for chat: a reply to a family message always runs
  # Mindsets::ASSISTANT.
  #
  # The jobs it is given: a task whose time has come (dispatch, every minute
  # from the heartbeat thread; a task starts nothing by itself, and it reads
  # tasks as they were asked, so it belongs inside); the heartbeat; the
  # check of a document from outside; telling the family a task's result;
  # an outside task, when its job starts (ResearchWorker). For now every
  # inside job's only candidate is Mindsets::ASSISTANT.
  #
  # choose: picks among the candidates (mindsets/router.md). It may only
  # pick one of them; for an outside task, the active Mindsets that run
  # outside, which already passed every check. Whatever it picks, the job
  # can do no more than that Mindset allows; a wrong pick costs quality,
  # not a boundary. An answer that names no candidate, or a failed call,
  # leaves the first (the default). With one candidate it asks nothing.
  class Router
    # llm: an endpoint, or a callable giving the one for a Mindset (its own,
    # else the side's). mindsets: a Mindsets::Store, whose router (if the
    # family replaced the preset) is used. db: for dispatch.
    def initialize(llm:, mindsets: nil, db: nil, logger: nil, clock: -> { Time.now })
      @llm = llm
      @mindsets = mindsets
      @db = db
      @logger = logger
      @clock = clock
    end

    def mindset = @mindsets&.effective("router") || Mindsets::ROUTER

    # The Mindsets an inside job may go to, the default first.
    def self.candidates = [Mindsets::ASSISTANT]

    # The Mindset an inside job goes to. card: what the job is about
    # ({question}), for choosing.
    def assign(card = {}) = choose(card, self.class.candidates)

    # The job that checks a task's document from outside before the inside
    # may trust it: its input is the document, untrusted, so it starts
    # tainted; its answer is a verdict on the document (Worker). nil when the
    # document is no longer in unchecked/.
    def inspect_job(task, documents)
      input = Prompts.inspect_document(task, documents) or return nil
      { mindset: assign({ "question" => Tasks.question(task) }).name, input: input, tainted: true, answer_as: "verdict" }
    end

    # The job that tells the family a task's result (or that it failed),
    # in the chat, as the task says; under the message that asked, if any.
    def result_job(task, documents)
      { mindset: assign({ "question" => Tasks.question(task) }).name, input: Prompts.result(task, documents),
        tell: Prompts.tell_if?(task) ? "tell_if" : "tell", reply_to: task["reply_to"] }
    end

    # Queues a job for every scheduled task whose time has come, and moves
    # each on: a one-off one is queued, a repeating one goes to its next
    # time; of the times a repeating one missed, only the latest may run,
    # and only within Tasks::GRACE_SECONDS. Returns the payloads queued.
    def dispatch(now = @clock.call)
      @db.scheduled_tasks.select { Time.iso8601(_1["due_at"]) <= now }.filter_map { dispatch_one(_1, now) }
    end

    # candidates: [Mindset], the default first. Returns one of them; with
    # one only, asks nothing.
    def choose(card, candidates)
      return candidates.first if candidates.size <= 1
      router = mindset
      llm = @llm.respond_to?(:chat) ? @llm : @llm.call(router)
      names = candidates.map(&:name)
      list = candidates.map { "- #{_1.name}: #{_1.description}" }.join("\n")
      messages = [{ "role" => "system", "content" => router.prompt },
                  { "role" => "user", "content" => "#{Research.card_lines(card).join("\n")}\n\n# Candidates\n#{list}" }]
      res = Inferences.with(stage: "route") { llm.chat(messages: messages, tools: nil, think: false) }
      text = OpenAICompatible.strip_thinking(res.dig("message", "content").to_s)
      name = text.scan(/[a-z][a-z0-9-]*/).find { names.include?(_1) }
      @logger&.info("route: #{name || "(no candidate named; #{names.first})"} among #{names.join(", ")}")
      candidates.find { _1.name == name } || candidates.first
    rescue StandardError => e
      @logger&.warn("route failed (#{e.class}: #{e.message}); #{candidates.first.name}")
      candidates.first
    end

    private

    def dispatch_one(task, now)
      due = Time.iso8601(task["due_at"])
      following = nil
      if (repeat = task["repeat"])
        following = Tasks.next_due(due, repeat)
        due, following = following, Tasks.next_due(following, repeat) while following <= now
      end
      run = following.nil? || now - due <= Tasks::GRACE_SECONDS
      m = run ? assign({ "question" => Tasks.question(task) }) : nil
      payload = run ? payload(task, due, now) : nil
      # The task as it was asked, for this time; its answer is said in the chat, as the task says.
      spec = run ? { input: Prompts.reminder(task, due_at: payload["due_at"], late_minutes: payload["late_minutes"]),
                     tell: task["tell"] || "tell" } : {}
      job_id = @db.dispatch_task(task["id"], payload: payload, mindset: m&.name, next_due_at: following&.iso8601, **spec)
      if job_id
        @logger&.info("task #{task["id"]} dispatched to #{m.name} (job #{job_id}, #{payload["late_minutes"]} min late)")
      elsif !run
        @logger&.info("task #{task["id"]}: skipped the time missed at #{due.iso8601}; next at #{following.iso8601}")
      end
      job_id && payload
    end

    # Which time this run is for.
    def payload(task, due, now) = { "task_id" => task["id"], "due_at" => due.iso8601, "late_minutes" => ((now - due) / 60).floor }
  end
end
