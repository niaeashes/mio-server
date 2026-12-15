require "time"

module Mio
  # The record (the records table): what every LLM session is made of, one
  # entry at a time, as it happened: the user's messages, what the model
  # said, its tool calls and their results. Nothing is ever changed or taken
  # back. The chat in the app is drawn from it (GET /api/records): showing
  # a tool call or an event as a card (a task registered, a credential
  # asked for) is the app's work. What is sent to a model is chosen from
  # it (Agent).
  #
  # The conversation is what was said in the chat: a user message (the
  # chat's user records), or what Mio said (the chat's assistant records
  # with content, tool calls or not). Nothing else is said: a result, an
  # answer with nothing in it, another job's records (DB::SAID).
  module Records
    # The model chose to say nothing (Prompts::NOTHING_TO_SAY): the same as
    # saying nothing, so it is kept as empty content.
    def self.silent?(content) = content.to_s.include?(Prompts::NOTHING_TO_SAY)

    # Whether a record of the chat was said (the same as DB::SAID, for one
    # already read).
    def self.said_in_chat?(r) = %w[user assistant].include?(r["role"]) && !r["content"].to_s.strip.empty?

    KEYS = %w[id session_id seq role content tool_calls tool_call_id name speaker_name user_id job_id created_at].freeze

    # A record as the API gives it.
    def self.json(r) = r.slice(*KEYS)
  end

  # The user's chat: one Chat Job that lives on, in one chat session.
  # User messages and events are given to the chat running now; when its
  # life is over (Sessions#gap_minutes since the last thing said, counted
  # from the last user message or what Mio said; events do not count), a
  # new chat (session and job) is made, and the one before ends.
  #
  # A chat job runs while it has input it has not answered, then waits
  # (Worker): running <-> waiting, and queued when new input comes. failed
  # is not its end: the next input wakes it, and the message it did not
  # answer is in what it sends next.
  #
  # Inputs differ in weight. A user message stops what the chat is
  # inferring (Agent: the answer it was getting is thrown away, not
  # recorded) and is taken in at once; an event waits for the next break
  # (Agent#deliver_events) and is given as the result of fetch_events.
  class Chats
    attr_writer :on_input

    # on_input: called after input was given (wakes the worker).
    def initialize(db:, sessions:, hub: nil, logger: nil, on_input: -> {}, clock: -> { Time.now })
      @db = db
      @sessions = sessions
      @hub = hub
      @logger = logger
      @on_input = on_input
      @clock = clock
      @mutex = Mutex.new
    end

    # The chat job alive now, or nil (none, or its life is over).
    def current
      job = @db.latest_chat_job
      job && !expired?(job) ? job : nil
    end

    # Whether the chat's life is over: it is not running, and nothing was
    # said in it for gap_minutes (since it started, if nothing was).
    def expired?(job)
      return false if job["status"] == "running"
      last = @db.last_said(job["session"])
      at = last ? last["created_at"] : job["created_at"]
      @clock.call - Time.iso8601(at) >= @sessions.gap_minutes * 60
    end

    # A user message, given to the chat (a new one if none is alive).
    # Returns its record.
    def post_message(content, speaker: nil, speaker_name: nil, user_id: nil)
      rec = @mutex.synchronize do
        job = open
        r = @db.add_record(session_id: job["session"], role: "user", content: content, speaker: speaker,
                           speaker_name: speaker_name, user_id: user_id)
        @db.wake_job(job["id"])
        r
      end
      Inferences.with(session: rec["session_id"]) { @logger&.info("message #{rec["id"]} from #{speaker_name || speaker}: #{content}") }
      publish(rec)
      @on_input.call
      rec
    end

    # Something that happened in the house, for the chat to hear of: kept
    # until the chat running then (a new one if none is alive) fetches it.
    # Callable from anywhere. kind: task_finished / credential_requested /
    # credential_set / credential_revoked; body: a JSON object.
    def post_event(kind, body)
      event = @db.add_event(kind, body)
      @mutex.synchronize { @db.wake_job(open["id"]) }
      @logger&.info("event #{event["id"]} (#{kind}) posted")
      @on_input.call
      event
    end

    # Whether the chat job has input it has not answered: its session ends
    # with a user message or a tool result, or (if it is the chat alive
    # now) there are events not delivered yet.
    def pending?(job)
      last = @db.last_record(job["session"])
      return true if last && %w[user tool].include?(last["role"])
      current&.dig("id") == job["id"] && @db.pending_events?
    end

    # How the chat stands, for the status the app is sent: its session and
    # job, the job's state (queued / running / waiting / failed), and the
    # last record of its session (through). nil when no chat is alive.
    def state
      job = current or return nil
      { "session" => job["session"], "job" => job["id"], "state" => job["status"],
        "through" => @db.last_record(job["session"])&.dig("id") }
    end

    # Gets input nobody is going to answer answered: the chat alive is
    # queued when it has input left, and events with no chat to take them
    # get one. At startup (a crash may have come between writing input and
    # waking the chat) and after a chat ended (Worker#rest).
    def nudge
      woken = @mutex.synchronize do
        job = current
        if job && pending?(job)
          @db.wake_job(job["id"])
        elsif !job && @db.pending_events?
          @db.wake_job(open["id"]) || true
        end
      end
      @on_input.call if woken
      woken
    end

    def publish(rec) = @hub&.publish("record", Records.json(rec))

    private

    # Call inside @mutex. The chat alive now, or a new one; the ones before
    # end.
    def open
      job = current
      return job if job
      session = @db.new_session
      id = @db.enqueue(mindset: Mindsets::CHAT.name, session: session, priority: "high")
      @db.end_chat_jobs(except: id)
      @logger&.info("chat job #{id} started in session #{session}")
      @db.job(id)
    end
  end
end
