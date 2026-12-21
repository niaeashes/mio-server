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
  #
  # A record may hold a part hidden from models (hidden_from_models: a JSON
  # object) beside its content: what the users gave that the models must
  # not read, while that they gave it is in the content (what they wrote
  # in place of a text Endorse refused, say). No model is sent it: what a
  # model reads of a record is its content and tool calls
  # (Agent.llm_message), and the history tools and their index read
  # content only. The server's code reads it (DB#record,
  # DB#session_records: a tool's resume is given the session's records),
  # and so do the users' apps (json). Hidden from models is all it is: no
  # place for a secret, nor kept any more privately than the rest of the
  # record. What may be kept nowhere (a credential's value) stays out of
  # the record, as before.
  module Records
    # The model chose to say nothing (Prompts::NOTHING_TO_SAY): the same as
    # saying nothing, so it is kept as empty content.
    def self.silent?(content) = content.to_s.include?(Prompts::NOTHING_TO_SAY)

    # Whether a record of the chat was said (the same as DB::SAID, for one
    # already read).
    def self.said_in_chat?(r) = %w[user assistant].include?(r["role"]) && !r["content"].to_s.strip.empty?

    # A user record with nothing in it is what the users did, not what they
    # wrote: it is input (the chat goes on from it), but nothing of it is
    # sent to a model. What they did is in its part hidden from models, for
    # the tool whose call waited for it to read and tell as that call's
    # result: {"call" => the call's id, "response" => a Response
    # (Tools.response)} (Chats#choose).
    def self.act?(r) = r["role"] == "user" && r["content"].to_s.empty?

    # The Response a record gives the call of this id (an act's), or nil.
    def self.response_to(r, call_id)
      return nil unless act?(r) && r.dig("hidden_from_models", "call") == call_id
      Tools.response(r.dig("hidden_from_models", "response"))
    end

    # The calls of the session's last request with tool calls that have no
    # result yet, each with the id of its record (record_id). records: a
    # session's, in id order. Each one's tool says what it comes to when
    # the job runs (Agent: Tool's resume), so once a job has run, a call
    # left open is one that waits (for the users, say: ask_choice, ask_user,
    # request_credential); before, it may be one a crash cut off too.
    def self.open_calls(records)
      open = []
      records.each do |r|
        open = r["tool_calls"].map { _1.merge("record_id" => r["id"]) } if r["role"] == "assistant" && r["tool_calls"]
        open.reject! { _1["id"] == r["tool_call_id"] } if r["role"] == "tool"
      end
      open
    end

    # Whether the session (its records, in id order) has input it has not
    # answered: it ends with a user message, or with a tool result while no
    # call is open (open_calls: while one waits, only its result is input,
    # and once it is there the call waits no more). A user message is input
    # even then: the call's tool says what it comes to (ask_choice's closes).
    def self.input_left?(records)
      case records.last&.dig("role")
      when "user" then true
      when "tool" then open_calls(records).empty?
      else false
      end
    end

    KEYS = %w[id session_id seq role content tool_calls tool_call_id name speaker_name user_id hidden_from_models created_at].freeze

    # A record as the API gives it (to the users' apps: what it holds
    # hidden from models too, which is the users' own).
    def self.json(r) = r.slice(*KEYS)
  end

  # The user's chat: one chat session that lives on (a session that is no
  # task's: Sessions). User messages and events are given to the chat
  # session alive now; when its life is over (Sessions#gap_minutes since
  # the last thing said, counted from the last user message or what Mio
  # said; events do not count), a new chat session is begun, and the one
  # before is left as it is.
  #
  # The chat runs (a job: Jobs, run by a Worker) while its session has
  # input it has not answered, then waits: no job, until new input queues
  # one. failed is not its end: the next input wakes it, and the message
  # it did not answer is in what it sends next.
  #
  # Inputs differ in weight. A user message stops what the chat is
  # inferring (Agent: the answer it was getting is thrown away, not
  # recorded) and is taken in at once; an event waits for the next break
  # (Agent#deliver_events) and is given as the result of fetch_events.
  class Chats
    class Error < StandardError; end
    # A choice that is not one of the options.
    class NoOption < Error; end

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
      # A chat session begun that has no records yet: {session, at}.
      @begun = nil
    end

    # The chat session alive now, or nil (none, or its life is over).
    def current
      session = latest or return nil
      expired?(session) ? nil : session
    end

    # The newest chat session, alive or not, or nil.
    def latest = [@begun&.dig(:session), @db.latest_chat_session].compact.max

    # Whether the chat session's life is over: it is not running, and
    # nothing was said in it for gap_minutes (since it began, if nothing
    # was).
    def expired?(session)
      return false if @db.jobs.status(session) == "running"
      at = @db.last_said(session)&.dig("created_at") || @db.session_started_at(session)
      at = at ? Time.iso8601(at) : (@begun&.dig(:session) == session ? @begun[:at] : nil)
      at.nil? || @clock.call - at >= @sessions.gap_minutes * 60
    end

    # A user message, given to the chat (a new one if none is alive).
    # Returns its record.
    def post_message(content, speaker: nil, speaker_name: nil, user_id: nil)
      rec = @mutex.synchronize do
        session = open
        r = @db.add_record(session_id: session, role: "user", content: content, speaker: speaker,
                           speaker_name: speaker_name, user_id: user_id)
        @db.jobs.wake(session, chat: true)
        r
      end
      Inferences.with(session: rec["session_id"]) { @logger&.info("message #{rec["id"]} from #{speaker_name || speaker}: #{content}") }
      publish(rec)
      @on_input.call
      rec
    end

    # Something that happened in the house, for the chat to hear of: kept
    # until the chat running then (a new one if none is alive) fetches it.
    # Callable from anywhere. kind: task_finished / task_question /
    # credential_requested / credential_set / credential_revoked; body: a
    # JSON object. call: the id of the tool call that posts it, when a tool
    # does, so that its tool can find it (DB#events_of_call); the chat is
    # not given it.
    def post_event(kind, body, call: nil)
      event = @db.add_event(kind, body, tool_call_id: call)
      @mutex.synchronize { @db.jobs.wake(open, chat: true) }
      @logger&.info("event #{event["id"]} (#{kind}) posted")
      @on_input.call
      event
    end

    # The users choose for the chat's ask_choice (an open call:
    # Records.open_calls, that they have neither written nor chosen after):
    # that they did is kept in the chat as a user record with nothing said
    # (Records.act?), and the chat is woken. The call's result is its
    # tool's to give from it (Tools#choice_resumed). choice: the name of one
    # of its options. Returns the record; Error when the chat is not
    # waiting for this call, or there is no such option.
    def choose(tool_call_id, choice, speaker: nil, speaker_name: nil, user_id: nil)
      rec = @mutex.synchronize do
        session = current or raise Error, "the chat is not waiting for a choice"
        records = @db.session_records([session])
        call = Records.open_calls(records).find { _1["id"] == tool_call_id.to_s && _1.dig("function", "name") == "ask_choice" }
        raise Error, "the chat is not waiting for this choice" unless call && !Tools.answered_after?(records, call)
        names = Array(call.dig("function", "arguments", "options")).filter_map { _1["name"] if _1.is_a?(Hash) }
        raise NoOption, "there is no option #{choice.to_s.inspect}" unless names.include?(choice.to_s)
        r = @db.add_record(session_id: session, role: "user", content: "", speaker: speaker, speaker_name: speaker_name,
                           user_id: user_id,
                           hidden_from_models: { "call" => call["id"], "response" => { "fields" => { "option" => choice.to_s } } })
        @db.jobs.wake(session, chat: true)
        r
      end
      @logger&.info("choice #{tool_call_id}: #{choice} by #{speaker_name}")
      publish(rec)
      @on_input.call
      rec
    end

    # Whether the chat session has input it has not answered
    # (Records.input_left?), or (if it is the chat alive now) there are
    # events not delivered yet. Not events while a call is open (it waits
    # for the users' choice): nothing goes on until they choose or write.
    def pending?(session)
      records = @db.session_records([session])
      return true if Records.input_left?(records)
      Records.open_calls(records).empty? && current == session && @db.pending_events?
    end

    # How the chat stands, for the status the app is sent: its session,
    # its state (queued / running / failed, or waiting: no job), and the
    # last record of its session (through). nil when no chat is alive.
    def state
      session = current or return nil
      { "session" => session, "state" => @db.jobs.status(session) || "waiting",
        "through" => @db.last_record(session)&.dig("id") }
    end

    # Gets input nobody is going to answer answered: the chat alive (or,
    # at startup, the newest, alive or not: a crash may have cut it off) is
    # queued when it has input left, and events with no chat to take them
    # get one. At startup (a crash may have come between writing input and
    # waking the chat) and after a chat ended (Worker#rest). At startup, a
    # call left open is run too: its tool says whether it still waits or
    # was cut off (Agent).
    def nudge(startup: false)
      woken = @mutex.synchronize do
        session = startup ? latest : current
        if session && (pending?(session) || (startup && Records.open_calls(@db.session_records([session])).any?))
          @db.jobs.wake(session, chat: true)
        elsif !current && @db.pending_events?
          @db.jobs.wake(open, chat: true) || true
        end
      end
      @on_input.call if woken
      woken
    end

    def publish(rec) = @hub&.publish("record", Records.json(rec))

    private

    # Call inside @mutex. The chat session alive now, or a new one; the
    # jobs of the ones before are dropped (a running one ends when it
    # rests: Worker#rest).
    def open
      session = current
      return session if session
      session = @db.new_session
      @begun = { session: session, at: @clock.call }
      @db.jobs.drop_chats(except: session)
      @logger&.info("chat session #{session} begun")
      session
    end
  end
end
