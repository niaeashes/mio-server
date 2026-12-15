require "time"

module Mio
  # What a job is given besides the family's messages: the input of a job
  # that is not the chat (jobs.input; its session's first record), and the
  # events the chat hears of (Chats#post_event).
  module Prompts
    # The chat's answer when it has nothing to tell (an event not worth
    # telling): kept in the record as an empty answer (Records.silent?).
    NOTHING_TO_SAY = "NOTHING_TO_SAY"

    WEEKDAYS = %w[Sun Mon Tue Wed Thu Fri Sat].freeze

    TASK = <<~MD
      Carry out this task with the tools you have.
      If you could not find out, say so. Do not fill gaps with guesses.
    MD

    # The input of a task's job: the task (what was cleansed, nothing
    # else), the time, and what to do.
    def self.task_input(content, now: Time.now)
      lines = Tasks.lines(content)
      lines << "(Current date and time: #{now.strftime("%Y-%m-%d")}(#{WEEKDAYS[now.wday]}) #{now.strftime("%H:%M")})"
      "#{lines.join("\n")}\n\n#{TASK}"
    end

    # The event for a task that ended: [kind, body]. Failed: why, in a few
    # words.
    def self.task_event(task)
      body = { "task" => task["id"], "question" => Tasks.question(task), "requested_at" => Agent.stamp(task["created_at"]),
               "requested_by" => who(task), "status" => task["status"] }
      body["error"] = task["error"].to_s.empty? ? "it could not be done" : task["error"] unless task["status"] == "done"
      ["task_finished", body]
    end

    def self.who(task) = task["requested_by"].to_s.empty? ? "the user" : task["requested_by"]
  end
end
