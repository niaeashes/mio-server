module Mio
  # Runs jobs (Jobs: in memory), one at a time, on a thread of its own.
  # Every job has a priority: high (the user's chat), middle (a task's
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
  # A job runs one session (the chat's, or a task's) with its Mindset, by
  # the Agent, until the session has nothing left to answer. The Mindset is
  # the boundary; the job only follows it. The chat's is named; a task's is
  # the one its task was given, or chosen by the Router when it first
  # starts (mindset_for). A task's input is its task (Prompts.task_input);
  # the task ends with its job.
  #
  # The chat runs until it has answered everything it was given, then
  # waits (its job is gone) and lets the thread go: a waiting chat never
  # holds it. New input queues it again.
  class Worker
    PRIORITIES = Jobs::PRIORITIES
    # How often a busy worker looks for a more urgent job, besides when woken.
    WATCH_SECONDS = 5

    def self.rank(priority) = PRIORITIES.index(priority) || PRIORITIES.size

    attr_reader :takes, :name, :current
    # Workers, when it runs with others: woken together, one status.
    attr_writer :pool

    # takes: the priorities it runs, the highest first.
    # chats: the user's chat (Chats): whether a chat has input left, how
    # it stands (status), where a task's end is told.
    # agent_factory: call(on_status, on_record) => an Agent.
    # mindsets: a Mindsets::Store (the candidates for a task).
    # router: a Router, choosing a task's Mindset; without one, the first candidate.
    def initialize(db:, agent_factory:, hub:, logger:, chats: nil, takes: PRIORITIES,
                   mindsets: nil, router: nil, name: "worker")
      @db = db
      @jobs = db.jobs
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

    # Call after the queue is ready (Workers#start makes it again from the
    # tasks and the records first).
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
    # then it goes back to the queue. What is logged and inferred during
    # the job belongs to its session (Logs, Inferences).
    def run(job)
      Thread.handle_interrupt(Preempted => :never) do
        @mutex.synchronize { @running = job }
        begin
          Inferences.with(session: job["session"], task: job["task_id"]) { run_job(job) }
        ensure
          @mutex.synchronize { @running = nil }
        end
      end
    rescue Preempted
      # It may have ended before the interruption landed: then nothing goes back.
      back = @jobs.requeue(job["session"])
      @logger.info("session #{job["session"]} given up for a more urgent one#{"; back in the queue" if back}")
      publish_status
    end

    private

    def tick
      job = @mutex.synchronize { @handoff.tap { @handoff = nil } } || @jobs.claim(priorities: @takes)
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
        urgent = @jobs.claim(priorities: higher) or next
        @logger.info("session #{urgent["session"]} (#{urgent["priority"]}) cuts in on session #{job["session"]} (#{job["priority"]})")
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
    # it fails, the task fails with it; when it asked the users (ask_user,
    # request_credential), it waits for their answer, its task still
    # running (await). What fails in ending it fails neither: the task is
    # left running, and runs again (from its records) after a restart.
    def run_job(job)
      chat = chat?(job)
      session = job["session"]
      task_id = job["task_id"]
      task = nil
      mark = chat && @db.last_record(session)&.dig("id")
      begin
        task = task_id && @db.task(task_id)
        raise "task #{task_id} not found" if task_id && !task&.dig("content")
        @logger.info("session #{session} start (#{chat ? "chat" : "task #{task_id}"}, " \
                     "#{chat ? job["mindset"] : task["mindset"].to_s.empty? ? "mindset to be chosen" : task["mindset"]})")
        if task
          @db.start_task(task_id)
          task = @db.task(task_id)
          job = job.merge("started_at" => task["started_at"], "input" => Prompts.task_input(Tasks.content(task)))
        end
        @current = "Thinking"
        publish_status
        mindset = mindset_for(job, task)
        on_record = ->(r) { @chats&.publish(r) }
        @agent_factory.call(->(text) { @current = text; publish_status }, on_record).run(job, mindset)
        rest(job) if chat
      rescue StandardError => e
        @logger.error("session #{session} failed: #{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}")
        if task
          error = e.is_a?(NoMindset) ? e.message : "#{e.class}: #{e.message}"
          end_task(task_id, session, "failed", error: error)
        elsif task_id
          # Its task could not be read: nothing to end, but the job goes
          # (a failed job is the chat's alone, kept until new input).
          @jobs.finish(session)
        else
          @jobs.fail(session, "#{e.class}: #{e.message}")
        end
        # A user message that came during the run, or an event, is new
        # input it never saw: tried once more. The input it failed on is not
        # (it would fail on and on while the model is down).
        @jobs.wake(session, chat: true) if chat && (@db.user_record_after?(session, mark) || @db.pending_events?)
        return
      ensure
        @current = nil
        publish_status
      end
      return if chat
      # A call left open after a run is one that waits (Agent#resume_calls).
      Records.open_calls(@db.session_records([session])).empty? ? finish(job, task) : await(job)
    end

    # A task's job with a call that waits (for the users: ask_user,
    # request_credential): it waits until it is woken (what the users did
    # was kept: Tools#answer_task, Setup), then runs on from its records,
    # its call's tool giving the result (Tool's resume); queued at once
    # when input came while the job ran.
    def await(job)
      status = @jobs.rest(job["session"]) { Records.input_left?(@db.session_records([job["session"]])) }
      @logger.info("session #{job["session"]} #{status == "queued" ? "has its answer already" : "waits for the users' answer"}")
      (@pool || self).wake if status == "queued"
    end

    # The user's chat: its job runs with the chat Mindset (Chats).
    def chat?(job) = job["mindset"] == Mindsets::CHAT.name

    # A task's job is done: it ends its task.
    def finish(job, task)
      end_task(task["id"], job["session"], "done")
      (@pool || self).wake
    end

    # No Mindset can carry the task out: it fails with this message. Said
    # as what it means to the user (Mio is not set up for it), in the words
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

    # The Mindset the job runs with: the chat's, named; a task's, the one
    # its task was given when it first started (it keeps it when it goes on
    # later), or else chosen now by the Router among the Store's Mindsets,
    # checked again now; the task records it.
    def mindset_for(job, task)
      return Mindsets::CHAT if chat?(job)
      raise "session #{job["session"]} has no task to choose a Mindset for" unless task
      name = task["mindset"].to_s
      return choose(task) if name.empty?
      @mindsets&.get(name) or raise NoMindset, "Mio is no longer set up to carry out this task (its Mindset #{name} is gone or cannot be used)"
    end

    def choose(task)
      candidates = Array(@mindsets&.all)
      route = if @router
                @router.choose(Tasks.content(task), candidates, holds: @db.task_attribute(task["id"]))
              else
                Router::Route.new(mindset: candidates.first, recipe: nil)
              end
      pending = @mindsets.respond_to?(:pending) ? @mindsets.pending : []
      m = route.mindset or raise NoMindset, self.class.not_set_up(route.recipe, pending: pending)
      @db.set_task_mindset(task["id"], m.name)
      m
    end

    # The chat has answered everything: it waits, or is queued again when
    # input came after it last looked (decided with what the records say
    # then: Jobs#rest). One that a newer chat session has taken over ends
    # instead, and what it left is given to the chat alive (Chats#nudge).
    def rest(job)
      session = job["session"]
      latest = @chats ? @chats.latest : @db.latest_chat_session
      if latest && latest != session
        @jobs.finish(session)
        @chats&.nudge
        return @logger.info("session #{session} ends: chat session #{latest} has taken over")
      end
      awaiting = nil
      status = @jobs.rest(session) do
        records = @db.session_records([session])
        awaiting = Records.open_calls(records).any?
        Records.input_left?(records) || (!awaiting && @db.pending_events?)
      end
      @logger.info("session #{session} #{status == "queued" ? "has input left" : awaiting ? "waits for the users' choice" : "waits"}")
    end

    # Ends the task and its job, and tells the chat.
    def end_task(task_id, session, status, error: nil)
      @db.end_task(task_id, status: status, error: error)
      @jobs.finish(session)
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

    # The queue is made again first: the tasks that have not ended (Jobs#restore),
    # and the chat with what it left (Chats#nudge).
    def start
      @db.jobs.restore
      @chats&.nudge(startup: true)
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
      { "text" => text || "", "queued" => db.jobs.counts["queued"], "research" => db.jobs.task_count, "chat" => chats&.state }
    end
  end
end
