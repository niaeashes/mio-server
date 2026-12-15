require "time"

module Mio
  # Tasks: work the family asked for, kept in the tasks table.
  #
  #   proposed (the model wrote it; not checked)
  #     -> cleansed (external: cleansed, may go out / internal: as proposed)
  #          -> queued -> running -> done / failed
  #     -> blocked (may not go out)
  #
  # A task also says how the family is told (tell: always / tell_if: only
  # when there is something to tell).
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
    KINDS = { "research" => "research" }.freeze
    TELLS = %w[tell tell_if].freeze
    STATUS_WORDS = { "proposed" => "proposed", "cleansed" => "checked", "queued" => "queued", "running" => "running",
                     "done" => "done", "failed" => "failed", "blocked" => "blocked from going outside" }.freeze

    # What the task works on, or what was proposed when it never got that far.
    def self.content(task) = task["content"] || task["proposed"] || {}

    # What it is about: a research task's question.
    def self.question(task) = content(task)["question"].to_s

    # "question (search terms: a / b, URL: …)"
    def self.describe(content)
      extra = []
      extra << "search terms: #{content["queries"].join(" / ")}" unless Array(content["queries"]).empty?
      extra << "URL: #{content["urls"].join(" ")}" unless Array(content["urls"]).empty?
      extra.empty? ? content["question"].to_s : "#{content["question"]} (#{extra.join(", ")})"
    end
  end

  # Where the inside's create_task lands. An external research task is
  # saved as proposed, cleansed (Privacy::Cleanser) and, unless blocked,
  # queued as a research job. What went out is in the call's result (the
  # record), which the app shows.
  class TaskDesk
    # on_queued: called after a task is queued (wakes the research worker).
    attr_writer :on_queued

    def initialize(db:, cleanser: nil, logger: nil, on_queued: -> {})
      @db = db
      @cleanser = cleanser
      @logger = logger
      @on_queued = on_queued
    end

    # content: {question, queries, urls}. url_sources: {url => message id},
    # kept inside the house only. Returns the saved task.
    # tell: how the family is told its result (tell / tell_if).
    def research(content, origin:, origin_job_id: nil, requested_by: nil, reply_to: nil, url_sources: nil, tell: "tell")
      task = @db.add_task(scope: "external", kind: "research", proposed: content, origin: origin, origin_job_id: origin_job_id,
                          requested_by: requested_by, reply_to: reply_to, url_sources: url_sources,
                          tell: tell)
      verdict = @cleanser.check(content)
      if verdict[:blocked]
        @db.block_task(task["id"], verdict[:blocked])
        @logger&.info("task #{task["id"]} blocked (#{verdict[:blocked]})")
        return @db.task(task["id"])
      end
      @db.cleanse_task(task["id"], verdict[:card])
      # The default; the Router may choose another outside one when it starts.
      @db.queue_task(task["id"], mindset: Mindsets::RESEARCH.name)
      @logger&.info("task #{task["id"]} queued")
      @on_queued.call
      @db.task(task["id"])
    end
  end

  # Runs research jobs on a thread of its own, so the chat goes on while the
  # outside is searching. Each job gets a fresh Research
  # (research_factory.call(mindset): the task's Mindset, chosen by the
  # Router when it starts) that is given the task's question / queries /
  # urls only. Its result is written to unchecked/ (Documents); then the
  # inside's inspect job is queued, and the task stays running until that
  # has checked it (Worker#verdict_on). A task that failed ends here, and
  # the chat hears of it (an event).
  class ResearchWorker
    # on_report: called after the inside's next job is queued (wakes its worker).
    # sessions: decides the session each job runs in (Sessions).
    # mindsets: a Mindsets::Store (the family's Mindsets, candidates too).
    # router: a Router; without one, every task runs with RESEARCH.
    # chats: where a task's end is told (Chats#post_event).
    def initialize(db:, research_factory:, documents:, logger:, on_report: -> {}, on_status: -> {}, sessions: nil, mindsets: nil,
                   router: nil, chats: nil)
      @db = db
      @chats = chats
      @mindsets = mindsets
      @router = router
      @sessions = sessions || Sessions.new(db: db)
      @research_factory = research_factory
      @documents = documents
      @logger = logger
      @on_report = on_report
      @on_status = on_status
      @mutex = Mutex.new
      @cond = ConditionVariable.new
    end

    # Call after Worker#start, which puts jobs interrupted by a crash back
    # in the queue.
    def start
      @thread = Thread.new { loop { tick } }
      @thread.name = "mio-research"
      self
    end

    def wake = @mutex.synchronize { @cond.signal }

    def tick
      job = @db.claim_job(outside: true)
      unless job
        @mutex.synchronize { @cond.wait(@mutex, 30) }
        return
      end
      run(job)
    rescue StandardError => e
      @logger.error("research worker: #{e.class}: #{e.message}")
      sleep 1
    end

    # What is logged during the job belongs to it and its session (Logs):
    # one research job is one session, its tool use included.
    def run(job)
      session = @sessions.for_job(job)
      Inferences.with(job_id: job["id"], session: session) { run_job(job.merge("session" => session)) }
    end

    def run_job(job)
      task_id = DB.task_id(job["payload"])
      task = task_id && @db.task(task_id)
      unless task&.dig("content")
        @db.finish_job(job["id"], status: "failed", error: "task #{task_id.inspect} not found")
        return
      end
      @logger.info("research job #{job["id"]} start (task #{task_id})")
      @db.start_task(task_id)
      @on_status.call
      begin
        research = @research_factory.call(mindset_for(task, job))
        note = Inferences.with(job_id: job["id"], stage: "research") do
          research.run(Research.card(task["content"]), state: job["state"]) { @db.save_job_state(job["id"], _1) }
        end
        name = @documents.write(task_id: task_id, question: task["content"]["question"], markdown: note["markdown"],
                                sources: note["sources"], origin: "research")
        inspect = next_router.inspect_job(task.merge("document" => name), @documents)
        @db.research_done(job["id"], task_id, document: name, next_job: inspect)
      rescue StandardError => e
        @logger.error("research job #{job["id"]} failed: #{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}")
        end_task(task_id, "failed", error: "#{e.class}: #{e.message}", job_id: job["id"])
      else
        # Handed to its check: what fails from here does not fail the task.
        @logger.info("research job #{job["id"]} done (#{name}, #{note["markdown"].length} chars)")
        # Not in unchecked/ any more (moved by hand): nothing to check.
        end_task(task_id, "done") unless inspect
      end
      @on_report.call
      @on_status.call
    end

    # Makes the inside's job that comes next: the check of the document.
    def next_router = @router || Router.new(llm: nil, logger: @logger)

    def end_task(task_id, status, error: nil, job_id: nil)
      @db.end_task(task_id, status: status, error: error, job_id: job_id)
      @chats&.post_event(*Prompts.task_event(@db.task(task_id), @documents))
    end

    # The candidates are what may run outside: RESEARCH (the default) and
    # the active Mindsets of that side, checked again now. A resumed job
    # keeps the one it was given; otherwise the Router picks, and the task
    # and the job record it.
    def mindset_for(task, job)
      research = @mindsets&.effective("research") || Mindsets::RESEARCH
      others = Array(@mindsets&.active_all).reject { Mindsets::PRESETS.key?(_1.name) }.select { _1.side == "outside" }
      candidates = [research, *others]
      if (name = task["mindset"])
        return candidates.find { _1.name == name } || raise("mindset #{name} is not active")
      end
      m = @router ? @router.choose(task["content"], candidates) : candidates.first
      @db.set_task_mindset(task["id"], m.name)
      @db.set_job_mindset(job["id"], m.name)
      m
    end
  end
end
