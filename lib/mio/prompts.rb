require "time"

module Mio
  # What a job is given besides the user's messages: the input of a job
  # that is not the chat (a task's: its session's first record), and the
  # events the chat hears of (Chats#post_event).
  module Prompts
    # The chat's answer when it has nothing to tell (an event not worth
    # telling): kept in the record as an empty answer (Records.silent?).
    NOTHING_TO_SAY = "NOTHING_TO_SAY"

    WEEKDAYS = %w[Sun Mon Tue Wed Thu Fri Sat].freeze

    # A time as the model is shown it, local: "2026-12-18(Fri) 13:45".
    # time: a Time, or an ISO 8601 string (as stored).
    def self.stamp(time)
      t = (time.is_a?(String) ? Time.iso8601(time) : time).getlocal
      t.strftime("%Y-%m-%d(#{WEEKDAYS[t.wday]}) %H:%M")
    end

    TASK = <<~MD
      Carry out this task with the tools you have.
      If you could not find out, say so. Do not fill gaps with guesses.
    MD

    # The input of a task's job: the task (its question and urls, nothing
    # else), the time, and what to do.
    def self.task_input(content, now: Time.now)
      lines = Tasks.lines(content)
      lines << "(Current date and time: #{stamp(now)})"
      "#{lines.join("\n")}\n\n#{TASK}"
    end

    # The event for a task that ended: [kind, body]. Failed: why, in a few
    # words.
    def self.task_event(task)
      body = { "task" => task["id"], "question" => Tasks.question(task), "requested_at" => stamp(task["created_at"]),
               "status" => task["status"] }
      body["error"] = task["error"].to_s.empty? ? "it could not be done" : task["error"] unless task["status"] == "done"
      ["task_finished", body]
    end
  end
end
