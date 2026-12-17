require "time"

module Mio
  # Tasks: work the user asked for, kept in the tasks table.
  #
  #   queued -> running -> done / failed
  #
  # A task only records what was asked and what came of it. When it ends,
  # the chat hears of it (an event); what to tell the user, and whether
  # to, is the chat's to decide.
  #
  # What the task works on (content) is what the chat wrote. Its result is
  # a document (Documents, unchecked/), whose name the task keeps.
  #
  # Two rules belong to tasks:
  # - what it is given was written by the chat: it starts having read the
  #   user's data (internal_read), until Declassify lets the whole task
  #   cross (declassify).
  # - what a task's job may do follows from its Attribute (Flow): once it
  #   has brought in what was written outside and not endorsed, it changes
  #   nothing of Mio's nor anything outside. What it writes is an
  #   unchecked document.
  module Tasks
    # Moves the task's Attribute on as the block says (given the one it
    # has, it returns the next), and appends the change to the audit with
    # its cause (created / tool_call / declassify / endorse) and detail:
    # read, decided and written as one, so jobs of one task running at
    # once each see what the other did. => the Attribute it has after.
    def self.change_attribute(db, task_id, cause, detail = {})
      db.atomically do
        from = db.task_attribute(task_id)
        to = yield(from)
        next from if to == from
        db.set_task_attribute(task_id, to)
        Audit.record(db, "attribute_changed", { "cause" => cause, **detail, "from" => from.map(&:to_s), "to" => to.map(&:to_s) },
                     task: task_id)
        to
      end
    end

    # Declassify's judgment of the whole task (texts): when it may cross,
    # internal_read becomes declassified_read. => why not, or nil when it
    # may. Judged and moved as one, so nothing that comes in meanwhile goes
    # unjudged.
    def self.declassify(db, task_id, privacy:)
      db.atomically do
        found, why = Declassify.judge(texts(db, task_id), privacy: privacy)
        # What was found, never the text nor what of it was found.
        Audit.record(db, "declassify", { "declassified" => why.nil?, "found" => found }, task: task_id)
        change_attribute(db, task_id, "declassify") { Flow.declassify(_1) } unless why
        why
      end
    end

    # Endorse's judgment of the whole task: when it may be taken in,
    # external_* becomes endorsed_*. => why not, or nil when it may.
    def self.endorse(db, task_id)
      db.atomically do
        why = texts(db, task_id).lazy.filter_map { Endorse.denial(_1) }.first
        Audit.record(db, "endorse", { "endorsed" => why.nil? }, task: task_id)
        change_attribute(db, task_id, "endorse") { Flow.endorse(_1) } unless why
        why
      end
    end

    # Everything in the task: what it was given, and its session as it
    # was recorded (what came in, what its model wrote and called with).
    def self.texts(db, task_id)
      task = db.task(task_id) or return []
      given = outgoing(content(task))
      records = task["session"] ? db.session_records([task["session"]]) : []
      [given["question"].to_s, *Array(given["urls"]).map(&:to_s),
       *records.flat_map { [_1["content"].to_s, *Array(_1["tool_calls"]).map { |c| JSON.generate(c["function"] || {}) }] }]
        .reject(&:empty?)
    end

    # What the task works on.
    def self.content(task) = task["content"] || {}

    # What it is about: its question.
    def self.question(task) = content(task)["question"].to_s

    # What of a task goes out: its question and urls, nothing else.
    def self.outgoing(content) = content.to_h.transform_keys(&:to_s).slice("question", "urls")

    # The task as models read it (its job, the Router).
    def self.lines(content)
      task = outgoing(content)
      lines = ["# Task", "Question: #{task["question"]}"]
      lines << "URL: #{task["urls"].join(" ")}" unless Array(task["urls"]).empty?
      lines
    end

    # "question (URL: …)"
    def self.describe(content)
      urls = Array(content["urls"])
      urls.empty? ? content["question"].to_s : "#{content["question"]} (URL: #{urls.join(" ")})"
    end
  end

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
