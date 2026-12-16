module Mio
  # Runs jobs, one at a time, on a thread of its own. Every job has a
  # priority (jobs.priority): high (the user's chat), middle (a task's
  # job), low (reserved: scheduled work). A worker takes the priorities it
  # is given (mio.yml workers), the highest waiting first, oldest first
  # within one.
  #
  # A worker that also takes lower priorities gives a lower job up when one
  # of a higher priority comes: it claims that job first, then interrupts
  # the job it is running (Preempted, which lands only while a model is
  # being called: Inferences::Meter), puts it back in the queue and runs
  # the new one. The job given up resumes from where it was: its records.
  #
  # Every job runs the same way: with its Mindset, by the Agent. The
  # Mindset is the boundary; the job only follows it. The chat's is named
  # where it is made; every other job has its Mindset chosen by the Router
  # when it starts (mindset_for). What it is to do is in its input; the
  # task ends with it.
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
    # sessions: decides the session each job runs in (Sessions).
    # chats: the user's chat (Chats): whether a chat has input left, how
    # it stands (status), where a task's end is told.
    # agent_factory: call(on_status, on_record) => an Agent.
    # mindsets: a Mindsets::Store (the candidates for a job).
    # router: a Router, choosing a job's Mindset; without one, the first candidate.
    def initialize(db:, agent_factory:, hub:, logger:, sessions: nil, chats: nil, takes: PRIORITIES,
                   mindsets: nil, router: nil, name: "worker")
      @db = db
      @sessions = sessions || Sessions.new(db: db)
      @chats = chats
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
    # waiting, how the chat stands (Chats#state): the user is told it was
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
          Inferences.with(job_id: job["id"], session: session, task: DB.task_id(job["payload"])) { run_job(job.merge("session" => session)) }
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
    # done; a failed one is failed (the user sees it in the status) until
    # new input wakes it. A task's job, done, ends its task (finish); when
    # it fails, the task fails with it; when it asked the users (ask_user),
    # it waits for their answer, its task still running (await). What fails
    # in ending it fails neither: the job is left running, and runs again
    # (from its records) after a restart.
    def run_job(job)
      chat = chat?(job)
      task_id = DB.task_id(job["payload"])
      task = nil
      mark = chat && @db.last_record(job["session"])&.dig("id").to_i
      begin
        task = task_id && @db.task(task_id)
        raise "task #{task_id} not found" if task_id && !task&.dig("content")
        @logger.info("job #{job["id"]} start (#{chat ? "chat" : task ? "task #{task_id}" : "job"}, " \
                     "#{job["mindset"].to_s.empty? ? "mindset to be chosen" : job["mindset"]})")
        @db.start_task(task_id) if task
        @current = "Thinking"
        publish_status
        mindset = mindset_for(job, task)
        on_record = ->(r) { @chats&.publish(r) }
        @agent_factory.call(->(text) { @current = text; publish_status }, on_record).run(job, mindset)
        rest(job) if chat
      rescue StandardError => e
        @logger.error("job #{job["id"]} failed: #{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}")
        if task
          error = e.is_a?(NoMindset) ? e.message : "#{e.class}: #{e.message}"
          end_task(task_id, "failed", error: error, job_id: job["id"])
        else
          @db.finish_job(job["id"], status: "failed", error: "#{e.class}: #{e.message}")
        end
        # A user message that came during the run, or an event, is new
        # input it never saw: tried once more. The input it failed on is not
        # (it would fail on and on while the model is down).
        if chat && (@db.user_record_after?(job["session"], mark) || @db.pending_events?)
          @db.wake_job(job["id"])
        end
        return
      ensure
        @current = nil
        publish_status
      end
      return if chat
      call = Records.awaited_call(@db.session_records([job["session"]]))
      call ? await(job, call) : finish(job, task)
    end

    # A task's job that asked the users: it waits until the chat gives their
    # answer as the call's result (Tools#answer_task), then runs on from
    # its records.
    def await(job, call)
      status = @db.rest_awaiting(job["id"], job["session"], call)
      @logger.info("job #{job["id"]} #{status == "queued" ? "has its answer already" : "waits for the users' answer"}")
      (@pool || self).wake if status == "queued"
    end

    # The user's chat: its job runs with the chat Mindset (Chats).
    def chat?(job) = job["mindset"] == Mindsets::CHAT.name

    # A job that is not the chat is done; a task's ends its task.
    def finish(job, task)
      if task
        end_task(task["id"], "done", job_id: job["id"])
      else
        @db.finish_job(job["id"], status: "done")
      end
      (@pool || self).wake
    end

    # No Mindset can carry the job out: it fails with this message. Said as
    # what it means to the user (Mio is not set up for it), in the words
    # of the skill that handles it (skills/can-mio-do-this.md); with the
    # recipe the router proposes, when it does, so the chat can offer it.
    class NoMindset < StandardError; end
    NOT_SET_UP = "Mio is not set up to carry out this task yet"

    # pending: [[Mindset, why]] (Mindsets::Store#pending), which were not
    # candidates: the task may be one of theirs.
    def self.not_set_up(recipe = nil, pending: [])
      text = NOT_SET_UP
      unless pending.empty?
        text += ". Set up but not usable yet, so not tried: " +
                pending.map { |m, why| "#{m.name} (#{m.description}; #{why})" }.join(", ") +
                ". Do not start this again until that is done"
      end
      recipe ? "#{text}. It can be set up with the recipe #{recipe.name}: #{recipe.heading}" : text
    end

    # The Mindset the job runs with: the chat's, named; any other job's, the
    # one it was given when it started (a job resumed after a crash keeps
    # the one its task recorded), or else chosen now by the Router among
    # the Store's Mindsets, checked again now; the task and the job record
    # it.
    def mindset_for(job, task)
      return Mindsets::CHAT if chat?(job)
      name = job["mindset"].to_s
      name = task["mindset"].to_s if name.empty? && task
      return choose(job, task) if name.empty?
      @mindsets&.get(name) or raise NoMindset, "Mio is no longer set up to carry out this task (its Mindset #{name} is gone or cannot be used)"
    end

    def choose(job, task)
      raise "job #{job["id"]} has no task to choose a Mindset for" unless task
      candidates = Array(@mindsets&.all)
      route = @router ? @router.choose(Tasks.content(task), candidates) : Router::Route.new(mindset: candidates.first, recipe: nil)
      pending = @mindsets.respond_to?(:pending) ? @mindsets.pending : []
      m = route.mindset or raise NoMindset, self.class.not_set_up(route.recipe, pending: pending)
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
      awaiting = Records.awaited_call(@db.session_records([job["session"]]))
      status = @db.rest_chat(job["id"], job["session"], awaiting: awaiting)
      @logger.info("job #{job["id"]} #{status == "queued" ? "has input left" : awaiting ? "waits for the users' choice" : "waits"}")
    end

    # Ends the task (with job_id, its job too), and tells the chat.
    def end_task(task_id, status, error: nil, job_id: nil)
      @db.end_task(task_id, status: status, error: error, job_id: job_id)
      @chats&.post_event(*Prompts.task_event(@db.task(task_id)))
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
