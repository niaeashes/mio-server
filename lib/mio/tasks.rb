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
  # What the task works on (content) is what the chat wrote. What came of
  # it is the last answer in its session (get_task).
  #
  # Two rules belong to tasks:
  # - what it is given was written by the chat: it starts having read the
  #   user's data (internal_read), until Declassify lets the whole task
  #   cross (declassify).
  # - what a task's job may do follows from its Attribute (Flow): once it
  #   has brought in what was written outside and not endorsed, it changes
  #   nothing of Mio's nor anything outside.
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
    # unjudged. By its rules; or, given shown (what the users were shown of
    # the task: texts) and whether they allowed it, by the users (judged).
    def self.declassify(db, task_id, privacy:, shown: nil, allowed: false)
      judged(db, task_id, "declassify", shown, allowed) { Declassify.judge(_1, privacy: privacy) }
    end

    # Endorse's judgment of the whole task: when it may be taken in,
    # external_* becomes endorsed_*. => why not, or nil when it may. By
    # its rules, or by the users, as declassify.
    def self.endorse(db, task_id, shown: nil, allowed: false)
      judged(db, task_id, "endorse", shown, allowed) { |texts| [nil, texts.lazy.filter_map { Endorse.denial(_1) }.first] }
    end

    # What each judgment of the whole task is audited as, and how it moves
    # the Attribute.
    JUDGMENTS = { "declassify" => ["declassified", ->(attr) { Flow.declassify(attr) }],
                  "endorse" => ["endorsed", ->(attr) { Flow.endorse(attr) }] }.freeze

    # The whole task judged (how: declassify / endorse). By the rules (the
    # block, given its texts: [what kind of thing was found, why not], why
    # nil when it may); or by the users, who judged what they were shown
    # (shown): it may when they allowed it and the task holds just that
    # still. Audited with who judged (by: rules / users) and what was
    # found, never the text nor what of it was found.
    def self.judged(db, task_id, how, shown, allowed)
      done, move = JUDGMENTS.fetch(how)
      db.atomically do
        texts = texts(db, task_id)
        found, why =
          if shown.nil? then yield(texts)
          elsif !allowed then [nil, "the users did not allow it"]
          elsif texts != shown then [nil, "what the task holds now is not what the users were shown"]
          else [nil, nil]
          end
        by = shown.nil? ? "rules" : "users"
        Audit.record(db, how, { done => why.nil?, "found" => found, "by" => by }.compact, task: task_id)
        change_attribute(db, task_id, how, { "by" => by }) { move.(_1) } unless why
        why
      end
    end
    private_class_method :judged

    # Everything in the task: what it was given, and its session as it
    # was recorded (what came in, what its model wrote and called with).
    def self.texts(db, task_id)
      task = db.task(task_id) or return []
      given = outgoing(content(task))
      records = task["session_id"] ? db.session_records([task["session_id"]]) : []
      [given["question"].to_s, *Array(given["urls"]).map(&:to_s),
       *records.flat_map { [_1["content"].to_s, *Array(_1["tool_calls"]).map { |c| JSON.generate(c["function"] || {}) }] }]
        .reject(&:empty?)
    end

    # The calls the jobs of the tasks not ended yet wait on
    # (Records.waiting_call), oldest task first: each [task, call (with its
    # session_id), the session's records].
    def self.waiting_calls(db)
      db.open_tasks.filter_map do |task|
        session = task["session_id"] or next
        records = db.session_records([session])
        call = Records.waiting_call(records) or next
        [task, call.merge("session_id" => session), records]
      end
    end

    # What the task works on.
    def self.content(task) = task["content"] || {}

    # The URLs the user gave it (start_task's urls), normalized.
    def self.urls(task) = Array(content(task)["urls"]).filter_map { URLs.normalize(_1) }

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
end
