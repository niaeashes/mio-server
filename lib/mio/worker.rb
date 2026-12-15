module Mio
  # The inside's inference queue: one thread, jobs strictly in order. Outside
  # jobs (research) are not taken here; they run on the ResearchWorker's
  # thread.
  class Worker
    # documents: where tasks' results are (Documents); an inspect job moves
    # its document, a document job links to it.
    # sessions: decides the session each job runs in (Sessions).
    # router: chooses the Mindset of the jobs this worker queues.
    def initialize(db:, agent_factory:, hub:, persona:, logger:, documents: nil, sessions: nil, router: nil)
      @db = db
      @sessions = sessions || Sessions.new(db: db)
      @documents = documents
      @router = router || Router.new(llm: nil, logger: logger)
      @agent_factory = agent_factory
      @hub = hub
      @persona = persona
      @logger = logger
      @mutex = Mutex.new
      @cond = ConditionVariable.new
      @current = nil
    end

    def start
      @db.requeue_running
      @thread = Thread.new { loop { tick } }
      @thread.name = "mio-worker"
      publish_status
      self
    end

    def wake = @mutex.synchronize { @cond.signal }

    # research: research jobs waiting or running on the outside.
    def publish_status(text = @current)
      @hub.publish("status", { "text" => text || "", "queued" => @db.queued_count, "research" => @db.research_count })
    end

    private

    def tick
      job = @db.claim_job(outside: false)
      unless job
        @mutex.synchronize { @cond.wait(@mutex, 30) }
        return
      end
      run(job)
    rescue StandardError => e
      @logger.error("worker: #{e.class}: #{e.message}")
      sleep 1
    end

    # What is logged during the job belongs to it and its session (Logs).
    def run(job)
      job = adopt(job) or return
      session = @sessions.for_job(job)
      Inferences.with(job_id: job["id"], session: session) { run_job(job.merge("session" => session)) }
    end

    # The job's answer is used as decided when it was made (answer_as):
    # - reply: said in the chat (under reply_to, if any), with what the job
    #   changed, and a link to its task's document once that is checked.
    #   Nothing when it stays silent (tell_if).
    # - verdict: says nothing; moves its task's document (verdict_on).
    # A failed job still shows what it was, so the family is not left
    # unaware, unless it was told only when there is something to tell.
    def run_job(job)
      task = (id = DB.task_id(job["payload"])) && @db.task(id)
      @logger.info("job #{job["id"]} start (#{job["message_id"].to_i.positive? ? "message #{job["message_id"]}" : job["answer_as"]}, #{job["mindset"]})")
      # A one-off task whose time has come runs now (the others are not queued).
      @db.start_scheduled_run(task["id"]) if task
      agent = @agent_factory.call(->(text) { @current = text; publish_status })
      answer = agent.run(job)
      if job["answer_as"] == "verdict"
        verdict_on(job, task, answer)
      else
        # What the job changed goes with the reply, so the history shows it.
        actions = agent.respond_to?(:actions) ? agent.actions : nil
        msg = answer && @db.add_message(role: "assistant", content: answer, reply_to: job["reply_to"], actions: actions)
        @hub.publish("message", msg) if msg
        link_document(job, task) if msg
        @logger.info("job #{job["id"]} done#{" (nothing to say)" unless msg}")
      end
      @db.finish_job(job["id"], status: "done")
      @db.end_scheduled_run(task["id"], status: "done") if task
    rescue StandardError => e
      @logger.error("job #{job["id"]} failed: #{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}")
      @db.finish_job(job["id"], status: "failed", error: "#{e.class}: #{e.message}")
      @db.end_scheduled_run(task["id"], status: "failed", error: "#{e.class}: #{e.message}") if task
      if (content = failure_note(job, task))
        msg = @db.add_message(role: "assistant", kind: "error", content: content, reply_to: job["reply_to"])
        @hub.publish("message", msg)
      end
    ensure
      @current = nil
      publish_status
    end

    def failure_note(job, task)
      return nil if job["tell"] == "tell_if" || (task && Prompts.tell_if?(task))
      return @persona.error_message unless task
      "#{@persona.error_message} (#{task["kind"] == "todo" ? "reminder" : "research"}: #{Tasks.question(task)})"
    end

    # Moves the task's document by the verdict (Prompts.verdict). A checked
    # one is born, and the family is told (Router#result_job); a
    # quarantined one is not, for now.
    def verdict_on(job, task, answer)
      verdict = Prompts.verdict(answer)
      @documents.move(task["document"], verdict) if task["document"]
      @logger.info("job #{job["id"]} done: #{task["document"] || "task #{task["id"]}'s result"} is #{verdict}")
      return unless verdict == "checked"
      spec = @router.result_job(task, @documents)
      @db.enqueue(0, mindset: spec.delete(:mindset), payload: { "task_id" => task["id"] }, **spec)
    end

    # A job queued before jobs carried their input (it named a kind; DB)
    # gets its input now, as it would be made today; a heartbeat is left to
    # the next one. Returns the job to run, or nil.
    def adopt(job)
      return job unless job["input"].nil? && job["message_id"].to_i.zero? && job["answer_as"] == "reply" && job["legacy_kind"]
      task = (id = DB.task_id(job["payload"])) && @db.task(id)
      spec = case job["legacy_kind"]
             when "reminder"
               task && { input: Prompts.reminder(task, due_at: job.dig("payload", "due_at"), late_minutes: job.dig("payload", "late_minutes").to_i) }
             when "report"
               task && ((task["status"] == "done" && @router.inspect_job(task, @documents)) || @router.result_job(task, @documents))
             end
      unless spec
        @db.finish_job(job["id"], status: "failed", error: "a #{job["legacy_kind"]} job from before jobs carried their input")
        return nil
      end
      spec = spec.except(:mindset).merge(answer_as: spec[:answer_as] || "reply")
      @db.set_job_spec(job["id"], **spec)
      @db.job(job["id"])
    end

    # "Document: <title>" under the reply, when the job's task left a
    # checked document that is still there. Never fails the job.
    def link_document(job, task)
      name = task&.dig("document") or return
      return unless @documents&.locate(name) == "checked"
      doc = @documents.read("checked", name) or return
      msg = @db.add_message(role: "assistant", kind: "document_link", content: "Document: #{doc["title"]}", reply_to: job["reply_to"],
                            document: name)
      @hub.publish("message", msg)
    rescue StandardError => e
      @logger.error("job #{job["id"]}: could not link the document: #{e.class}: #{e.message}")
    end
  end
end
