module Mio
  # Runs jobs, one at a time, on a thread of its own. Every job has a
  # priority (jobs.priority): high (the family's chat), middle (a task: its
  # outside job and the check of its result), low (reserved: scheduled
  # work). A worker takes the priorities it is given (mio.yml workers), the
  # highest waiting first, oldest first within one.
  #
  # A worker that also takes lower priorities gives a lower job up when one
  # of a higher priority comes: it claims that job first, then interrupts
  # the job it is running (Preempted, which lands only while a model is
  # being called: Inferences::Meter), puts it back in the queue and runs
  # the new one. The job given up resumes from where it was: an inside job
  # from its records, an outside job from its checkpoint.
  #
  # The inside's jobs (Mindsets::INSIDE) run with the Agent. Any other is a
  # task's outside job: it runs with Research (or FakeOutside), on the card
  # only; its result is written to unchecked/ (Documents) and the check of
  # it is queued, and the task stays running until that has checked it
  # (verdict_on).
  #
  # A chat job (Chats) is run until it has answered everything it was given,
  # then waits (running -> waiting) and lets the thread go: a waiting chat
  # never holds it. New input queues it again. Any other job runs once and
  # ends.
  class Worker
    PRIORITIES = DB::PRIORITIES
    # How often a busy worker looks for a more urgent job, besides when woken.
    WATCH_SECONDS = 5

    def self.rank(priority) = PRIORITIES.index(priority) || PRIORITIES.size

    attr_reader :takes, :name, :current
    # Workers, when it runs with others: woken together, one status.
    attr_writer :pool

    # takes: the priorities it runs, the highest first.
    # documents: where tasks' results are (Documents); an inspect job moves
    # its document.
    # sessions: decides the session each job runs in (Sessions).
    # chats: the family's chat (Chats): whether a chat has input left, how
    # it stands (status), where a task's end is told.
    # research_factory: call(mindset) => a Research, for outside jobs.
    # mindsets: a Mindsets::Store (the family's Mindsets, candidates for a task).
    # router: a Router, choosing a task's Mindset; without one, the first candidate.
    def initialize(db:, agent_factory:, hub:, logger:, documents: nil, sessions: nil, chats: nil, takes: PRIORITIES,
                   research_factory: nil, mindsets: nil, router: nil, name: "worker")
      @db = db
      @sessions = sessions || Sessions.new(db: db)
      @chats = chats
      @documents = documents
      @agent_factory = agent_factory
      @research_factory = research_factory
      @mindsets = mindsets
      @router = router
      @hub = hub
      @logger = logger
      @takes = PRIORITIES & takes
      raise ArgumentError, "takes: #{takes.inspect} (#{PRIORITIES.join(" / ")})" if @takes.empty?
      @name = name
      @mutex = Mutex.new
      @cond = ConditionVariable.new
      @current = nil
      @running = nil
      @handoff = nil
    end

    # Call after the queue is ready (Workers#start puts jobs interrupted by a
    # crash back first).
    def start
      @thread = Thread.new { loop { tick } }
      @thread.name = "mio-#{@name}"
      if @takes.size > 1
        @watcher = Thread.new { loop { watch } }
        @watcher.name = "mio-#{@name}-watch"
      end
      self
    end

    def wake = @mutex.synchronize { @cond.broadcast }

    # text: what the job is doing now. research: tasks' outside jobs
    # waiting or running. chat: how the chat stands (Chats#state): the
    # family is told it was received, is being answered, or failed, here.
    def publish_status(text = @current)
      return @pool.publish_status if @pool
      @hub.publish("status", { "text" => text || "", "queued" => @db.queued_count, "research" => @db.research_count,
                               "chat" => @chats&.state })
    end

    # Runs one claimed job to its end, or until it is given up (Preempted):
    # then it goes back to the queue. What is logged during the job belongs
    # to it and its session (Logs).
    def run(job)
      Thread.handle_interrupt(Preempted => :never) do
        @mutex.synchronize { @running = job }
        begin
          session = @sessions.for_job(job)
          Inferences.with(job_id: job["id"], session: session) { run_job(job.merge("session" => session)) }
        ensure
          @mutex.synchronize { @running = nil }
        end
      end
    rescue Preempted
      # It may have ended before the interruption landed: then nothing goes back.
      back = @db.requeue_job(job["id"])
      @logger.info("job #{job["id"]} given up for a more urgent one#{"; back in the queue" if back}")
      publish_status
    end

    private

    def tick
      job = @mutex.synchronize { @handoff.tap { @handoff = nil } } || @db.claim_job(priorities: @takes)
      unless job
        @mutex.synchronize { @cond.wait(@mutex, 30) }
        return
      end
      run(job)
    rescue StandardError => e
      @logger.error("#{@name}: #{e.class}: #{e.message}")
      sleep 1
    end

    # While a job runs that a higher priority it takes may cut in on: claims
    # such a job when one waits, hands it over, and interrupts the running
    # one. Claimed first, so it is never interrupted for nothing.
    def watch
      @mutex.synchronize do
        @cond.wait(@mutex, WATCH_SECONDS)
        job = @running
        next unless job && @handoff.nil?
        higher = @takes.select { self.class.rank(_1) < self.class.rank(job["priority"]) }
        next if higher.empty?
        urgent = @db.claim_job(priorities: higher) or next
        @logger.info("job #{urgent["id"]} (#{urgent["priority"]}) cuts in on job #{job["id"]} (#{job["priority"]})")
        @handoff = urgent
        @thread.raise(Preempted)
      end
    rescue StandardError => e
      @logger.error("#{@name} watch: #{e.class}: #{e.message}")
      sleep 1
    end

    def run_job(job)
      return run_outside(job) unless Mindsets::INSIDE.key?(job["mindset"])
      run_inside(job)
    end

    # verdict: moves its task's document (verdict_on), and the task ends.
    # A chat waits for its next input when done; a failed one is failed (the
    # family sees it in the status) until new input wakes it.
    def run_inside(job)
      task = (id = DB.task_id(job["payload"])) && @db.task(id)
      chat = job["mindset"] == Mindsets::CHAT.name
      @logger.info("job #{job["id"]} start (#{chat ? "chat" : job["answer_as"]}, #{job["mindset"]})")
      @current = "Thinking"
      publish_status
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
      end_task(task["id"], "failed", error: "its result could not be checked") if job["answer_as"] == "verdict" && task
    ensure
      @current = nil
      publish_status
    end

    # A task's outside job: its Mindset is chosen (mindset_for), the card
    # goes to it, and what it writes waits in unchecked/ for its check. A
    # task that failed ends here, and the chat hears of it (an event).
    def run_outside(job)
      task_id = DB.task_id(job["payload"])
      task = task_id && @db.task(task_id)
      unless task&.dig("content")
        @db.finish_job(job["id"], status: "failed", error: "task #{task_id.inspect} not found")
        return
      end
      @logger.info("outside job #{job["id"]} start (task #{task_id})")
      @db.start_task(task_id)
      publish_status
      begin
        runner = outside_runner(mindset_for(task, job))
        note = Inferences.with(job_id: job["id"], stage: "research") do
          runner.run(Research.card(task["content"]), state: job["state"]) { @db.save_job_state(job["id"], _1) }
        end
        name = @documents.write(task_id: task_id, question: task["content"]["question"], markdown: note["markdown"],
                                sources: note["sources"], origin: "research")
        inspect = next_router.inspect_job(task.merge("document" => name), @documents)
        @db.research_done(job["id"], task_id, document: name, next_job: inspect)
      rescue StandardError => e
        @logger.error("outside job #{job["id"]} failed: #{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}")
        end_task(task_id, "failed", error: "#{e.class}: #{e.message}", job_id: job["id"])
      else
        # Handed to its check: what fails from here does not fail the task.
        @logger.info("outside job #{job["id"]} done (#{name}, #{note["markdown"].length} chars)")
        # Not in unchecked/ any more (moved by hand): nothing to check.
        end_task(task_id, "done") unless inspect
      end
      (@pool || self).wake
      publish_status
    end

    def outside_runner(mindset)
      return FakeOutside.new if mindset.name == Mindsets::FAKE_OUTSIDE.name
      raise "outside jobs cannot run here" unless @research_factory
      @research_factory.call(mindset)
    end

    # Makes the inside's job that comes next: the check of the document.
    def next_router = @router || Router.new(llm: nil, logger: @logger)

    # The candidates are what may run outside: the family's active Mindsets
    # of that side, checked again now, and last FAKE_OUTSIDE, for when none
    # of them can do it. A resumed job keeps the one it was given; otherwise
    # the Router picks, and the task and the job record it.
    def mindset_for(task, job)
      others = Array(@mindsets&.active_all).reject { Mindsets::PRESETS.key?(_1.name) }.select { _1.side == "outside" }
      candidates = [*others, Mindsets::FAKE_OUTSIDE]
      if (name = task["mindset"])
        return candidates.find { _1.name == name } || raise("mindset #{name} is not active")
      end
      m = @router ? @router.choose(task["content"], candidates) : candidates.first
      @db.set_task_mindset(task["id"], m.name)
      @db.set_job_mindset(job["id"], m.name)
      m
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
        end_task(task["id"], "done")
      else
        end_task(task["id"], "failed", error: "its result did not pass the safety check")
      end
    end

    # Ends the task (with job_id, its outside job too), and tells the chat.
    def end_task(task_id, status, error: nil, job_id: nil)
      @db.end_task(task_id, status: status, error: error, job_id: job_id)
      @chats&.post_event(*Prompts.task_event(@db.task(task_id), @documents))
    end
  end

  # The workers mio.yml asks for, run together: woken together (any of
  # them may take what came), and one status for the app.
  class Workers
    attr_reader :all

    def initialize(workers, db:, hub:, chats: nil)
      @all = workers
      @db = db
      @hub = hub
      @chats = chats
      @all.each { _1.pool = self }
    end

    # Jobs interrupted by a crash go back to the queue first, and the chat
    # gets what it left.
    def start
      @db.requeue_running
      @chats&.nudge
      @all.each(&:start)
      publish_status
      self
    end

    def wake = @all.each(&:wake)

    # text: what the busiest worker of the highest priority is doing (the
    # chat's first).
    def publish_status
      text = @all.sort_by { Worker.rank(_1.takes.first) }.filter_map(&:current).first
      @hub.publish("status", { "text" => text || "", "queued" => @db.queued_count, "research" => @db.research_count,
                               "chat" => @chats&.state })
    end
  end
end
