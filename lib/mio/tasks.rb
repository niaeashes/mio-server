require "time"

module Mio
  # Tasks: work the family asked for, kept in the tasks table.
  #
  #   proposed (the model wrote it; not checked)
  #     -> cleansed (external: cleansed, may go out / internal: as proposed)
  #          -> queued -> running -> done / failed
  #     -> blocked (may not go out)
  #
  # A task only records what was asked and what came of it. When it ends,
  # the chat hears of it (an event); what to tell the family, and whether
  # to, is the chat's to decide.
  #
  # What the model wrote (proposed) and what the task works on (content)
  # are kept apart. Its result is a document (Documents, unchecked/), whose
  # name the task keeps.
  #
  # Two rules belong to tasks:
  # - external: cleansed before anything goes out (Privacy::Cleanser).
  # - a job that reads untrusted input is given no tool that changes
  #   anything: see Mindsets (taint; REPORT starts tainted). What it writes
  #   is an unchecked document.
  module Tasks
    SCOPES = %w[external internal].freeze
    STATUS_WORDS = { "proposed" => "proposed", "cleansed" => "checked", "queued" => "queued", "running" => "running",
                     "done" => "done", "failed" => "failed", "blocked" => "blocked from going outside" }.freeze

    # What the task works on, or what was proposed when it never got that far.
    def self.content(task) = task["content"] || task["proposed"] || {}

    # What it is about: its question.
    def self.question(task) = content(task)["question"].to_s

    # "question (URL: …)"
    def self.describe(content)
      urls = Array(content["urls"])
      urls.empty? ? content["question"].to_s : "#{content["question"]} (URL: #{urls.join(" ")})"
    end
  end

  # Where the inside's create_task lands. An external task is saved as
  # proposed, cleansed (Privacy::Cleanser) and, unless blocked, queued as an
  # outside job (middle priority; a Worker runs it). What went out is in
  # the call's result (the record), which the app shows.
  class TaskDesk
    # on_queued: called after a task is queued (wakes the workers).
    attr_writer :on_queued

    def initialize(db:, cleanser: nil, logger: nil, on_queued: -> {})
      @db = db
      @cleanser = cleanser
      @logger = logger
      @on_queued = on_queued
    end

    # content: {question, urls}. url_sources: {url => message id}, kept
    # inside the house only. Returns the saved task.
    def create(content, origin:, origin_job_id: nil, requested_by: nil, reply_to: nil, url_sources: nil)
      task = @db.add_task(scope: "external", proposed: content, origin: origin, origin_job_id: origin_job_id,
                          requested_by: requested_by, reply_to: reply_to, url_sources: url_sources)
      verdict = @cleanser.check(content)
      if verdict[:blocked]
        @db.block_task(task["id"], verdict[:blocked])
        @logger&.info("task #{task["id"]} blocked (#{verdict[:blocked]})")
        return @db.task(task["id"])
      end
      @db.cleanse_task(task["id"], verdict[:card])
      # Until its job starts: then the Worker chooses its Mindset (Router).
      @db.queue_task(task["id"], mindset: Mindsets::FAKE_OUTSIDE.name)
      @logger&.info("task #{task["id"]} queued")
      @on_queued.call
      @db.task(task["id"])
    end
  end
end
