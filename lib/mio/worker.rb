module Mio
  # The inside's inference queue: one thread, jobs strictly in order. Outside
  # jobs (research) are not taken here; they run on the ResearchWorker's
  # thread.
  #
  # A chat job (Chats) is run until it has answered everything it was given,
  # then waits (running -> waiting) and lets the thread go: a waiting chat
  # never holds it. New input queues it again. Any other job runs once and
  # ends.
  class Worker
    # documents: where tasks' results are (Documents); an inspect job moves
    # its document.
    # sessions: decides the session each job runs in (Sessions).
    # chats: the family's chat (Chats): whether a chat has input left, how
    # it stands (status), where a task's end is told.
    def initialize(db:, agent_factory:, hub:, logger:, documents: nil, sessions: nil, chats: nil)
      @db = db
      @sessions = sessions || Sessions.new(db: db)
      @chats = chats
      @documents = documents
      @agent_factory = agent_factory
      @hub = hub
      @logger = logger
      @mutex = Mutex.new
      @cond = ConditionVariable.new
      @current = nil
    end

    def start
      @db.requeue_running
      @chats&.nudge
      @thread = Thread.new { loop { tick } }
      @thread.name = "mio-worker"
      publish_status
      self
    end

    def wake = @mutex.synchronize { @cond.signal }

    # text: what the job is doing now. research: research jobs waiting or
    # running on the outside. chat: how the chat stands (Chats#state): the
    # family is told it was received, is being answered, or failed, here.
    def publish_status(text = @current)
      @hub.publish("status", { "text" => text || "", "queued" => @db.queued_count, "research" => @db.research_count,
                               "chat" => @chats&.state })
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
      session = @sessions.for_job(job)
      Inferences.with(job_id: job["id"], session: session) { run_job(job.merge("session" => session)) }
    end

    # verdict: moves its task's document (verdict_on), and the task ends.
    # A chat waits for its next input when done; a failed one is failed (the
    # family sees it in the status) until new input wakes it.
    def run_job(job)
      task = (id = DB.task_id(job["payload"])) && @db.task(id)
      chat = job["mindset"] == Mindsets::CHAT.name
      @logger.info("job #{job["id"]} start (#{chat ? "chat" : job["answer_as"]}, #{job["mindset"]})")
      publish_status("Thinking")
      on_record = ->(r) { @chats&.publish(r) }
      agent = @agent_factory.call(->(text) { @current = text; publish_status }, on_record)
      mark = chat && @db.last_record(job["session"])&.dig("id").to_i
      answer = agent.run(job)
      if job["answer_as"] == "verdict"
        @db.finish_job(job["id"], status: "done")
        verdict_on(job, task, answer)
      elsif chat
        rest(job)
      else
        @db.finish_job(job["id"], status: "done")
      end
    rescue StandardError => e
      @logger.error("job #{job["id"]} failed: #{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}")
      @db.finish_job(job["id"], status: "failed", error: "#{e.class}: #{e.message}")
      # A family message that came during the run, or an event, is new
      # input it never saw: tried once more. The input it failed on is not
      # (it would fail on and on while the model is down).
      if chat && (@db.family_record_after?(job["session"], mark) || @db.pending_events?)
        @db.wake_job(job["id"])
      end
      # The check could not be made: the task ends without a result.
      end_task(task, "failed", "its result could not be checked") if job["answer_as"] == "verdict" && task
    ensure
      @current = nil
      publish_status
    end

    # The chat has answered everything: it waits, or is queued again when
    # input came after it last looked (one step: DB#rest_chat). One that
    # another chat has taken over ends instead, and what it left is given
    # to the chat alive (Chats#nudge).
    def rest(job)
      latest = @db.latest_chat_job
      if latest && latest["id"] != job["id"]
        @db.finish_job(job["id"], status: "done")
        @chats&.nudge
        return @logger.info("job #{job["id"]} ends: chat #{latest["id"]} has taken over")
      end
      status = @db.rest_chat(job["id"], job["session"])
      @logger.info("job #{job["id"]} #{status == "queued" ? "has input left" : "waits"}")
    end

    # Moves the task's document by the verdict (Prompts.verdict), and ends
    # the task: done when its result passed the check; failed when it did
    # not (a quarantined result does not exist for the inside). The chat
    # hears of it (an event).
    def verdict_on(job, task, answer)
      verdict = Prompts.verdict(answer)
      @documents.move(task["document"], verdict) if task["document"]
      @logger.info("job #{job["id"]} done: #{task["document"] || "task #{task["id"]}'s result"} is #{verdict}")
      if verdict == "checked"
        end_task(task, "done")
      else
        end_task(task, "failed", "its result did not pass the safety check")
      end
    end

    def end_task(task, status, error = nil)
      @db.end_task(task["id"], status: status, error: error)
      @chats&.post_event(*Prompts.task_event(@db.task(task["id"]), @documents))
    end
  end
end
