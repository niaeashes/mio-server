module Mio
  # The inside's inference queue: one thread, jobs strictly in order. Research
  # jobs are not taken here; they run on the ResearchWorker's thread.
  class Worker
    SPOKEN = %w[heartbeat reminder report].freeze

    # documents: where tasks' results are (Documents); a report links to its document.
    # sessions: decides the session each job runs in (Sessions).
    def initialize(db:, agent_factory:, hub:, persona:, logger:, documents: nil, sessions: nil)
      @db = db
      @sessions = sessions || Sessions.new(db: db)
      @documents = documents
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

    # Heartbeat and reminder messages answer nothing (reply_to nil); a report
    # answers the message that asked for the research, if any. A silent or
    # failed heartbeat (or report of a heartbeat's task) shows nothing; only
    # the log knows. A failed reminder or report still shows what it was, so
    # the family is not left unaware.
    # What is logged during the job belongs to it and its session (Logs).
    def run(job)
      session = @sessions.for_job(job)
      Inferences.with(job_id: job["id"], session: session) { run_job(job.merge("session" => session)) }
    end

    def run_job(job)
      kind = job["kind"]
      spoken = SPOKEN.include?(kind)
      reply_to = case kind
                 when "report" then job.dig("payload", "reply_to")
                 when "heartbeat", "reminder" then nil
                 else job["message_id"]
                 end
      @logger.info("job #{job["id"]} start (#{spoken ? kind : "message #{job["message_id"]}"})")
      agent = @agent_factory.call(->(text) { @current = text; publish_status })
      reply = agent.run(job)
      # What the job changed goes with the reply, so the history shows it.
      actions = agent.respond_to?(:actions) ? agent.actions : nil
      msg = reply && @db.add_message(role: "assistant", content: reply, reply_to: reply_to, actions: actions)
      @db.finish_job(job["id"], status: "done")
      @hub.publish("message", msg) if msg
      link_document(job, reply_to) if msg && kind == "report"
      @logger.info("job #{job["id"]} done#{" (nothing to say)" unless msg}")
    rescue StandardError => e
      @logger.error("job #{job["id"]} failed: #{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}")
      @db.finish_job(job["id"], status: "failed", error: "#{e.class}: #{e.message}")
      content = case kind
                when "reminder" then "#{@persona.error_message} (reminder: #{job.dig("payload", "text")})"
                when "report"
                  task = (id = DB.task_id(job["payload"])) && @db.task(id)
                  "#{@persona.error_message} (research: #{task && Tasks.question(task)})" unless job.dig("payload", "origin") == "heartbeat"
                when "heartbeat" then nil
                else @persona.error_message
                end
      if content
        msg = @db.add_message(role: "assistant", kind: "error", content: content, reply_to: reply_to)
        @hub.publish("message", msg)
        link_document(job, reply_to) if kind == "report"
      end
    ensure
      @current = nil
      publish_status
    end

    # "Document: <title>" under the report, when the task left a
    # document that is still there and not quarantined. Never fails the job.
    def link_document(job, reply_to)
      task = (id = DB.task_id(job["payload"])) && @db.task(id)
      name = task&.dig("document") or return
      state = @documents&.locate(name)
      return if state.nil? || state == "quarantine"
      doc = @documents.read(state, name) or return
      msg = @db.add_message(role: "assistant", kind: "document_link", content: "Document: #{doc["title"]}", reply_to: reply_to,
                            document: name)
      @hub.publish("message", msg)
    rescue StandardError => e
      @logger.error("job #{job["id"]}: could not link the document: #{e.class}: #{e.message}")
    end
  end
end
