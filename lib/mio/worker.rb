module Mio
  # Runs jobs, one at a time, on a thread of its own. Every job has a
  # priority (jobs.priority): high (the family's chat), middle (a task's
  # jobs: its work and the check of its result), low (reserved: scheduled
  # work). A worker takes the priorities it is given (mio.yml workers), the
  # highest waiting first, oldest first within one.
  #
  # A worker that also takes lower priorities gives a lower job up when one
  # of a higher priority comes: it claims that job first, then interrupts
  # the job it is running (Preempted, which lands only while a model is
  # being called: Inferences::Meter), puts it back in the queue and runs
  # the new one. The job given up resumes from where it was: its records.
  #
  # Every job runs the same way: with its Mindset, by the Agent. The
  # Mindset is the boundary; the job only follows it. A task's job has its
  # Mindset chosen when it starts (mindset_for); what it is to do is in its
  # input, and it leaves its result with a tool (write_document). Then the
  # check of the result is queued (its input: the document; it judges with
  # judge_document), and the task ends with what that left.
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
    # agent_factory: call(on_status, on_record) => an Agent.
    # mindsets: a Mindsets::Store (the family's Mindsets, candidates for a task).
    # router: a Router, choosing a task's Mindset; without one, the first candidate.
    def initialize(db:, agent_factory:, hub:, logger:, documents: nil, sessions: nil, chats: nil, takes: PRIORITIES,
                   mindsets: nil, router: nil, name: "worker")
      @db = db
      @sessions = sessions || Sessions.new(db: db)
      @chats = chats
      @documents = documents
      @agent_factory = agent_factory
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

    # The status (Workers.status): what is being done now, the jobs
    # waiting, how the chat stands (Chats#state): the family is told it was
    # received, is being answered, or failed, here.
    def publish_status(text = @current)
      return @pool.publish_status if @pool
      @hub.publish("status", Workers.status(@db, text, @chats))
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

    # Runs the job with its Mindset. A chat waits for its next input when
    # done; a failed one is failed (the family sees it in the status) until
    # new input wakes it. A task's job, done, hands the task on
    # (task_job_done); when it fails, the task fails with it. What fails in
    # handing it on fails neither: the job is left running, and runs again
    # (from its records) after a restart.
    def run_job(job)
      chat = chat?(job)
      task_id = DB.task_id(job["payload"])
      task = nil
      check = job.dig("payload", "document")
      mark = chat && @db.last_record(job["session"])&.dig("id").to_i
      begin
        task = task_id && @db.task(task_id)
        raise "task #{task_id} not found" if task_id && !task&.dig("content")
        @logger.info("job #{job["id"]} start (#{chat ? "chat" : task ? "task #{task_id}#{" check" if check}" : "job"}, " \
                     "#{job["mindset"].to_s.empty? ? "mindset to be chosen" : job["mindset"]})")
        @db.start_task(task_id) if task && !check
        @current = "Thinking"
        publish_status
        mindset = mindset_for(job, task)
        if mindset.name == Mindsets::FAKE_OUTSIDE.name
          stand_in(task)
        else
          on_record = ->(r) { @chats&.publish(r) }
          @agent_factory.call(->(text) { @current = text; publish_status }, on_record).run(job, mindset)
        end
        rest(job) if chat
      rescue StandardError => e
        @logger.error("job #{job["id"]} failed: #{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}")
        if task
          error = check ? "its result could not be checked" : "#{e.class}: #{e.message}"
          end_task(task_id, "failed", error: error, job_id: job["id"])
        else
          @db.finish_job(job["id"], status: "failed", error: "#{e.class}: #{e.message}")
        end
        # A family message that came during the run, or an event, is new
        # input it never saw: tried once more. The input it failed on is not
        # (it would fail on and on while the model is down).
        if chat && (@db.family_record_after?(job["session"], mark) || @db.pending_events?)
          @db.wake_job(job["id"])
        end
        return
      ensure
        @current = nil
        publish_status
      end
      finish(job, task) unless chat
    end

    # The family's chat: its job runs with the chat Mindset (Chats).
    def chat?(job) = job["mindset"] == Mindsets::CHAT.name

    # A job that is not the chat is done; for a task, what comes next.
    def finish(job, task)
      if task
        task_job_done(job, task)
      else
        @db.finish_job(job["id"], status: "done")
      end
      (@pool || self).wake
    end

    # The task's job ended: without a result the task fails; with one, its
    # check is queued (a result moved out of unchecked/ by hand needs none).
    # The check ended: the task ends with where it put the result.
    def task_job_done(job, task)
      task = @db.task(task["id"])
      if (doc = job.dig("payload", "document"))
        @db.finish_job(job["id"], status: "done")
        case @documents.locate(doc)
        when "checked" then end_task(task["id"], "done")
        when "quarantine" then end_task(task["id"], "failed", error: "its result did not pass the safety check")
        when nil then end_task(task["id"], "failed", error: "its result is no longer there")
        else end_task(task["id"], "failed", error: "its result could not be checked")
        end
        @logger.info("job #{job["id"]} done: #{doc} is #{@documents.locate(doc) || "gone"}")
      elsif task["document"].nil?
        end_task(task["id"], "failed", error: "it ended without writing its result", job_id: job["id"])
      elsif (input = Prompts.check_input(task, @documents))
        @db.finish_job_then(job["id"], { mindset: Mindsets::CHECK.name, payload: { "task_id" => task["id"], "document" => task["document"] },
                                         input: input, tainted: true })
        @logger.info("job #{job["id"]} done: #{task["document"]} waits for its check")
      else
        @db.finish_job(job["id"], status: "done")
        end_task(task["id"], "done")
      end
    end

    # The Mindset the job runs with: the one it names (built in, or the
    # family's active one). A task's job names none until it starts: then
    # the candidates are the family's active Mindsets that do not touch the
    # family's data, checked again now, and last FAKE_OUTSIDE, for when none
    # of them can do it; the Router picks, and the task and the job record
    # it (a job resumed after a crash keeps the one its task recorded). A
    # task's own job may also write its result (DOCUMENT).
    def mindset_for(job, task)
      name = job["mindset"].to_s
      name = task["mindset"].to_s if name.empty? && task
      m = if name.empty?
            choose(job, task)
          else
            Mindsets.built_in(name) || Array(@mindsets&.active_all).find { _1.name == name } || raise("mindset #{name} is not active")
          end
      return m unless task && !job.dig("payload", "document") && !m.toolsets.include?(Mindsets::DOCUMENT)
      Mindsets::Mindset.new(**m.to_h, toolsets: [*m.toolsets, Mindsets::DOCUMENT])
    end

    def choose(job, task)
      raise "job #{job["id"]} names no Mindset" unless task
      others = Array(@mindsets&.active_all).reject { Mindsets::PRESETS.key?(_1.name) || _1.private_input? }
      candidates = [*others, Mindsets::FAKE_OUTSIDE]
      m = @router ? @router.choose(Tasks.content(task), candidates) : candidates.first
      @db.set_task_mindset(task["id"], m.name)
      @db.set_job_mindset(job["id"], m.name)
      m
    end

    # FAKE_OUTSIDE: no model, no tool. The result says the task could not
    # be carried out because no Mindset can do it yet.
    def stand_in(task)
      question = Tasks.question(task).gsub(/\s+/, " ").strip
      markdown = <<~MD.strip
        # #{question}

        ## Conclusion
        This could not be carried out: no Mindset that can do it is set up yet.

        ## Caveats
        - Nothing was looked up. A Mindset for this kind of task (and the toolsets it needs) has to be designed and approved first.
      MD
      name = @documents.write(task_id: task["id"], question: question, markdown: markdown, sources: [])
      @db.set_task_document(task["id"], name)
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

    # Ends the task (with job_id, its job too), and tells the chat.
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
      @hub.publish("status", self.class.status(@db, text, @chats))
    end

    # The status event. text: what is being done now. queued: jobs waiting.
    # research: tasks' jobs waiting or running (the key is from before;
    # apps read it). chat: how the chat stands (Chats#state).
    def self.status(db, text, chats)
      { "text" => text || "", "queued" => db.queued_count, "research" => db.task_job_count, "chat" => chats&.state }
    end
  end
end
