require "time"

module Mio
  # Tasks: work the user asked for, kept in the tasks table.
  #
  #   proposed (the model wrote it; not checked)
  #     -> cleansed (external: cleansed, may go out / internal: as proposed)
  #          -> queued -> running -> done / failed
  #     -> blocked (may not go out)
  #
  # A task only records what was asked and what came of it. When it ends,
  # the chat hears of it (an event); what to tell the user, and whether
  # to, is the chat's to decide.
  #
  # What the model wrote (proposed) and what the task works on (content)
  # are kept apart. Its result is a document (Documents, unchecked/), whose
  # name the task keeps.
  #
  # Two rules belong to tasks:
  # - external: cleansed before anything goes out (to be written again;
  #   every task is internal for now: Declassify).
  # - what a task's job may do follows from what it has done (Flow): once
  #   it has brought in what was written outside, it changes nothing of
  #   Mio's nor anything outside. What it writes is an unchecked document.
  module Tasks
    SCOPES = %w[external internal].freeze
    STATUS_WORDS = { "proposed" => "proposed", "cleansed" => "checked", "queued" => "queued", "running" => "running",
                     "done" => "done", "failed" => "failed", "blocked" => "blocked from going outside" }.freeze

    # What the task works on, or what was proposed when it never got that far.
    def self.content(task) = task["content"] || task["proposed"] || {}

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

  # Where start_task lands. Every task is internal for now: what the model
  # wrote is what the task works on, and it is queued as a job (middle
  # priority; a Worker runs it) whose input is the task. Its Mindset is
  # chosen when its job starts (Worker, Router).
  #
  # What it is given was written by the chat, which holds the user's data:
  # the task starts having read it (internal_read), unless Declassify lets
  # it cross, and then it starts having read it declassified (Flow).
  class TaskDesk
    # on_queued: called after a task is queued (wakes the workers).
    attr_writer :on_queued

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

    # content: {question, urls}. url_sources: {url => message id}. Returns
    # the saved task.
    def create(content, origin_job_id: nil, reply_to: nil, url_sources: nil)
      task = @db.add_task(scope: "internal", proposed: content, content: content, status: "cleansed", origin_job_id: origin_job_id,
                          reply_to: reply_to, url_sources: url_sources)
      out = Tasks.outgoing(content)
      why = Declassify.denial([out["question"], *Array(out["urls"])], privacy: @privacy)
      @db.set_task_history(task["id"], [why ? :internal_read : Flow.declassify(:internal_read)])
      @db.queue_task(task["id"], input: Prompts.task_input(content))
      @logger&.info("task #{task["id"]} queued#{" holding the user's data (#{why})" if why}")
      @on_queued.call
      @db.task(task["id"])
    end

    # How soon the task just queued begins (ask right after create): [:now]
    # when fewer tasks are ahead of it than workers run them, [:later,
    # ahead, lanes] when not, [:never] when no worker runs tasks, nil when
    # it is not known. A worker that runs the chat too begins it once the
    # chat's turn is done.
    def outlook
      return nil unless @lanes
      return [:never] if @lanes.zero?
      ahead = @db.task_job_count - 1
      ahead < @lanes ? [:now] : [:later, ahead, @lanes]
    end
  end
end
