module Mio
  # The jobs: what is to run now, kept in memory only. A job is one run of
  # a session up to where it has nothing left to answer (Agent): the
  # chat's session, or a task's. It has no state worth keeping: where the
  # session stands is in its records, and what a task is and how it stands
  # is the task's (Tasks). When the process ends the jobs are gone, and
  # they are made again from the tasks and the records (restore, and the
  # chat's Chats#nudge).
  #
  # One job per session at most:
  #
  #   queued -> running -> (gone)
  #                     -> queued (input came while it ran, or it was given up: Worker)
  #                     -> failed (the chat only; until new input wakes it)
  #
  # A session that waits (for input, or for the users' answer to a call:
  # Records.awaited_call) has no job; new input makes one (wake).
  #
  # A job's priority: high (the user's chat), middle (a task's), low
  # (reserved: scheduled work). See Worker.
  class Jobs
    PRIORITIES = %w[high middle low].freeze

    def initialize(db)
      @db = db
      @mutex = Mutex.new
      @jobs = {} # session => job
      @seq = 0
    end

    # A session with new input is queued (a new job; a failed chat's is
    # tried again). chat: whether the caller knows it as the chat's (Chats);
    # else it is a task's. Returns true when it was queued now, false when
    # it was queued or running already (a running one sees the input when
    # it rests: rest), or is not what it was woken as.
    def wake(session, chat: false)
      return false unless session
      @mutex.synchronize do
        job = @jobs[session]
        if job
          next false unless job["status"] == "failed"
          job.merge!("status" => "queued", "error" => nil)
          next true
        end
        job = build(session, chat) or next false
        @jobs[session] = job
        true
      end
    end

    # A queued job, marked running. priorities: only jobs of these, the
    # highest first; oldest first within one.
    def claim(priorities: PRIORITIES)
      @mutex.synchronize do
        job = @jobs.values.select { _1["status"] == "queued" && priorities.include?(_1["priority"]) }
                   .min_by { [PRIORITIES.index(_1["priority"]), _1["seq"]] }
        next nil unless job
        job["status"] = "running"
        job.dup
      end
    end

    # A running job given up for a more urgent one goes back to the queue
    # (it keeps its place); false when it was not running any more.
    def requeue(session)
      @mutex.synchronize do
        job = @jobs[session]
        next false unless job && job["status"] == "running"
        job["status"] = "queued"
        true
      end
    end

    # A running job done with its run: queued again when the block (asked
    # with the lock held, so no input slips between it and the change)
    # says there is input left, else gone (its session waits). Input is
    # written before its wake, so what came during the run is seen here.
    # Returns "queued" / "waiting", or nil when it was not running.
    def rest(session)
      @mutex.synchronize do
        job = @jobs[session]
        next nil unless job && job["status"] == "running"
        if yield
          job["status"] = "queued"
          "queued"
        else
          @jobs.delete(session)
          "waiting"
        end
      end
    end

    # The job ended (a task's, or a chat another took over).
    def finish(session) = @mutex.synchronize { @jobs.delete(session) }

    # A chat that failed stays failed (the status shows it) until new
    # input wakes it. A task's job that failed is gone: its task says how
    # it ended.
    def fail(session, error)
      @mutex.synchronize do
        job = @jobs[session] or next
        next @jobs.delete(session) unless job["kind"] == "chat"
        job.merge!("status" => "failed", "error" => error)
      end
    end

    # The chats' jobs but the one in `except` and a running one: a new chat
    # took over (a running one ends when it rests: Worker).
    def drop_chats(except:)
      @mutex.synchronize do
        @jobs.delete_if { |s, j| j["kind"] == "chat" && s != except && j["status"] != "running" }
      end
    end

    def get(session) = @mutex.synchronize { @jobs[session]&.dup }

    # queued / running / failed, or nil (no job: the session waits).
    def status(session) = get(session)&.dig("status")

    # How many jobs are running and queued.
    def counts
      @mutex.synchronize do
        %w[running queued].to_h { |s| [s, @jobs.values.count { _1["status"] == s }] }
      end
    end

    # Tasks' jobs queued or running.
    def task_count
      @mutex.synchronize { @jobs.values.count { _1["kind"] == "task" && %w[queued running].include?(_1["status"]) } }
    end

    # At startup: the tasks that have not ended are queued again, unless
    # they wait for the users' answer (Records.awaited_call). The chat is
    # Chats#nudge's.
    def restore
      @db.open_tasks.each do |t|
        next if Records.awaited_call(@db.session_records([t["session"]]))
        wake(t["session"])
      end
    end

    private

    # Call inside @mutex. A new queued job for the session, or nil. The
    # chat's only when woken as the chat and no task has the session; a
    # task's only when its task is found and has not ended. A session that
    # is neither gets no job: never the chat's Mindset by default.
    def build(session, chat)
      task = @db.task_of_session(session)
      return nil if chat ? task : !(task && DB::ACTIVE_TASK.include?(task["status"]))
      @seq += 1
      { "session" => session, "kind" => chat ? "chat" : "task", "task_id" => task&.dig("id"),
        "mindset" => chat ? Mindsets::CHAT.name : "", "priority" => chat ? "high" : "middle",
        "status" => "queued", "seq" => @seq, "error" => nil }
    end
  end
end
