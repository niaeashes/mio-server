module Mio
  # Where start_task lands. What the chat wrote is what the task works on,
  # and it is queued in a session of its own (a job: Jobs; middle
  # priority, a Worker runs it) whose input is the task. Its Mindset is
  # chosen when it first starts (Worker, Router).
  #
  # What it is given was written by the chat, which holds the user's data:
  # the task starts having read it (internal_read; Tasks).
  class TaskDesk
    # on_queued: called after a task is queued (wakes the workers).
    attr_writer :on_queued
    # What Declassify looks for when a task is judged (Tasks.declassify).
    attr_reader :privacy

    # privacy: Privacy (the private terms too); without, the fixed
    # patterns only. lanes: how many workers run tasks' jobs (take middle);
    # nil when not known.
    def initialize(db:, logger: nil, on_queued: -> {}, privacy: Privacy.new, lanes: nil)
      @db = db
      @lanes = lanes
      @logger = logger
      @on_queued = on_queued
      @privacy = privacy
    end

    # A task's job was queued again (it got its answer: Tools#answer_task).
    def wake = @on_queued.call

    # content: {question, urls}. origin_session / origin_call: the session
    # and the call (start_task) it was asked in. url_sources: {url =>
    # message id}. Returns the saved task.
    def create(content, origin_session: nil, origin_call: nil, reply_to: nil, url_sources: nil)
      task = @db.atomically do
        t = @db.add_task(content: content, origin_session: origin_session, origin_call: origin_call, reply_to: reply_to,
                         url_sources: url_sources)
        Tasks.change_attribute(@db, t["id"], "created") { Flow.after(_1, %i[internal_read]) }
        @db.task(t["id"])
      end
      @logger&.info("task #{task["id"]} queued")
      @on_queued.call
      task
    end

    # How soon the task just queued begins (ask right after create): [:now]
    # when fewer tasks are ahead of it than workers run them, [:later,
    # ahead, lanes] when not, [:never] when no worker runs tasks, nil when
    # it is not known. A worker that runs the chat too begins it once the
    # chat's turn is done.
    def outlook
      return nil unless @lanes
      return [:never] if @lanes.zero?
      ahead = @db.jobs.task_count - 1
      ahead < @lanes ? [:now] : [:later, ahead, @lanes]
    end
  end
end
