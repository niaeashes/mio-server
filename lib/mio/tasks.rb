require "time"
require "date"

module Mio
  # Tasks: work the family asked for, kept in the tasks table.
  #
  #   proposed (the model wrote it; not checked)
  #     -> cleansed (external: cleansed, may go out / internal: as proposed)
  #          -> queued -> running -> done / failed
  #     -> blocked (may not go out)
  #
  # A task may also say when (due_at, repeat) and how the family is told
  # (tell: always / tell_if: only when there is something to tell). One
  # with a time waits as scheduled; nothing starts it but the Router
  # (Router#dispatch), which hands it to a Mindset when its time comes:
  #
  #   scheduled -> queued -> running -> done / failed     (once)
  #   scheduled -> (a job each time) -> scheduled ...     (repeating)
  #   scheduled -> cancelled
  #
  # For now only todo tasks ({text}: what to do then; always told) have a
  # time, and they run inside, as they were asked (Mindsets::ASSISTANT).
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
    KINDS = { "research" => "research", "todo" => "to do" }.freeze
    TELLS = %w[tell tell_if].freeze
    STATUS_WORDS = { "scheduled" => "scheduled", "proposed" => "proposed", "cleansed" => "checked", "queued" => "queued",
                     "running" => "running", "done" => "done", "failed" => "failed", "blocked" => "blocked from going outside",
                     "cancelled" => "cancelled" }.freeze
    REPEATS = { "daily" => "every day", "weekdays" => "weekdays", "weekly" => "every week" }.freeze
    # A run later than this (the server was stopped or asleep) says it is
    # late; a repeating task's missed time later than this is skipped.
    GRACE_SECONDS = 3600

    # What the task works on, or what was proposed when it never got that far.
    def self.content(task) = task["content"] || task["proposed"] || {}

    # What it is about: a research task's question, a todo task's text.
    def self.question(task) = (content(task)["question"] || content(task)["text"]).to_s

    # "question (search terms: a / b, URL: …)"; a todo task's text.
    def self.describe(content)
      return content["text"].to_s if !content.key?("question") && content.key?("text")
      extra = []
      extra << "search terms: #{content["queries"].join(" / ")}" unless Array(content["queries"]).empty?
      extra << "URL: #{content["urls"].join(" ")}" unless Array(content["urls"]).empty?
      extra.empty? ? content["question"].to_s : "#{content["question"]} (#{extra.join(", ")})"
    end

    # "#5 2026-12-13(Sun) 07:00 every day Say it is time to take out the trash (requested by Emma)"
    def self.describe_scheduled(t)
      parts = ["##{t["id"]}", Agent.stamp(t["due_at"]), REPEATS[t["repeat"]], question(t)].compact.join(" ")
      t["requested_by"].to_s.empty? ? parts : "#{parts} (requested by #{t["requested_by"]})"
    end

    # ISO8601, seconds and offset optional (local time without an offset).
    def self.parse_time(text)
      m = text.to_s.strip.match(/\A(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d)(?::(\d\d)(?:\.\d+)?)?\s*(Z|[+-]\d\d:?\d\d)?\z/i)
      raise ArgumentError, "at must be an ISO8601 date and time (e.g. 2026-12-13T07:00:00+09:00)" unless m
      y, mo, d, h, mi, s = m.captures.first(6).map(&:to_i)
      zone = m[7] && (m[7].upcase == "Z" ? "+00:00" : m[7].sub(/(\d\d)(\d\d)\z/, '\1:\2'))
      Time.new(y, mo, d, h, mi, s, zone).localtime
    rescue ArgumentError => e
      raise if e.message.start_with?("at ")
      raise ArgumentError, "at is not a valid date and time"
    end

    # The first time to run: a "weekdays" one set on a weekend moves to Monday.
    def self.first_due(time, repeat) = repeat == "weekdays" && weekend?(time) ? next_due(time, repeat) : time

    # The next time after `time`, at the same local clock time.
    def self.next_due(time, repeat)
      date = time.to_date + (repeat == "weekly" ? 7 : 1)
      date += 1 while repeat == "weekdays" && (date.saturday? || date.sunday?)
      Time.new(date.year, date.month, date.day, time.hour, time.min, time.sec)
    end

    def self.weekend?(time) = time.saturday? || time.sunday?
  end

  # Where the inside's create_task and cancel_task land. An external
  # research task is saved as proposed, cleansed (Privacy::Cleanser) and,
  # unless blocked, queued as a research job and shown in the chat as
  # "Researching: …" (the task as it went out). A todo task is saved as
  # scheduled, as it was asked, for the Router to hand out when its time
  # comes.
  class TaskDesk
    MAX_SCHEDULED = 20
    MAX_TEXT_CHARS = 200

    # on_queued: called after a task is queued (wakes the research worker).
    attr_writer :on_queued

    def initialize(db:, cleanser: nil, hub: nil, logger: nil, on_queued: -> {}, clock: -> { Time.now })
      @db = db
      @cleanser = cleanser
      @hub = hub
      @logger = logger
      @on_queued = on_queued
      @clock = clock
    end

    # Waiting tasks, soonest first.
    def scheduled = @db.scheduled_tasks.sort_by { [Time.iso8601(_1["due_at"]), _1["id"]] }

    # A todo task to run at `at` (ISO8601), once or repeating. Raises
    # ArgumentError with what is wrong. Returns the saved task.
    def schedule(text:, at:, repeat: nil, origin:, requested_by: nil, origin_job_id: nil)
      text = text.to_s.gsub(/\s+/, " ").strip
      repeat = repeat.to_s.strip.downcase
      repeat = nil if repeat.empty? || repeat == "none"
      raise ArgumentError, "text is empty" if text.empty?
      raise ArgumentError, "text can be at most #{MAX_TEXT_CHARS} characters" if text.length > MAX_TEXT_CHARS
      raise ArgumentError, "repeat must be one of #{Tasks::REPEATS.keys.join(" / ")}" if repeat && !Tasks::REPEATS.key?(repeat)
      due = Tasks.parse_time(at)
      raise ArgumentError, "#{Agent.stamp(due.iso8601)} has already passed" if due <= @clock.call
      raise ArgumentError, "There can be at most #{MAX_SCHEDULED} scheduled tasks. Cancel one first" if scheduled.size >= MAX_SCHEDULED
      content = { "text" => text }
      @db.add_task(scope: "internal", kind: "todo", proposed: content, content: content, origin: origin, requested_by: requested_by,
                   origin_job_id: origin_job_id, status: "scheduled", due_at: Tasks.first_due(due, repeat).iso8601, repeat: repeat,
                   tell: "tell")
    end

    # Cancels a scheduled task. Raises ArgumentError when it is not waiting.
    def cancel(id)
      task = @db.task(id)
      raise ArgumentError, "There is no scheduled task ##{id} (see status)" unless task && @db.cancel_task(id)
      task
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
      task = @db.task(task["id"])
      msg = @db.add_message(role: "assistant", kind: "research", content: "Researching: #{Tasks.describe(task["content"])}", reply_to: reply_to)
      @hub&.publish("message", msg)
      @on_queued.call
      task
    end
  end

  # Runs research jobs on a thread of its own, so the chat goes on while the
  # outside is searching. Each job gets a fresh Research
  # (research_factory.call(mindset): the task's Mindset, chosen by the
  # Router when it starts) that is given the task's question / queries /
  # urls only. Its result is written to unchecked/ (Documents); then the
  # task is done and the inside's inspect job is queued (or failed: no
  # document, and a document job tells the family so).
  class ResearchWorker
    # on_report: called after the inside's next job is queued (wakes its worker).
    # sessions: decides the session each job runs in (Sessions).
    # mindsets: a Mindsets::Store (the family's Mindsets, candidates too).
    # router: a Router; without one, every task runs with RESEARCH.
    def initialize(db:, research_factory:, documents:, logger:, on_report: -> {}, on_status: -> {}, sessions: nil, mindsets: nil,
                   router: nil)
      @db = db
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
        done = task.merge("status" => "done", "document" => name)
        @db.finish_task(job["id"], task_id, status: "done", document: name,
                                             next_job: next_router.inspect_job(done, @documents) || next_router.result_job(done, @documents))
        @logger.info("research job #{job["id"]} done (#{name}, #{note["markdown"].length} chars)")
      rescue StandardError => e
        @logger.error("research job #{job["id"]} failed: #{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}")
        @db.finish_task(job["id"], task_id, status: "failed", error: "#{e.class}: #{e.message}",
                                             next_job: next_router.result_job(task.merge("status" => "failed"), @documents))
      end
      @on_report.call
      @on_status.call
    end

    # Makes the inside's job that comes next: the check of the document, or
    # telling the family the task failed.
    def next_router = @router || Router.new(llm: nil, logger: @logger)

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
