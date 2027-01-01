require "time"

module Mio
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
    def post_message(content, user_id: nil, speaker_name: nil)
      rec = @mutex.synchronize do
        session = open
        r = @db.add_record(session_id: session, role: "user", content: content, user_id: user_id, speaker_name: speaker_name)
        @db.jobs.wake(session, chat: true)
        r
      end
      Inferences.with(session: rec["session_id"]) { @logger&.info("message #{rec["id"]} from #{speaker_name || user_id}: #{content}") }
      publish(rec)
      @on_input.call
      rec
    end

    # Something that happened in the house, for the chat to hear of: kept
    # until the chat running then (a new one if none is alive) fetches it.
    # Callable from anywhere. kind: one of Tools::EVENT_NOTES (task_finished
    # / task_question / credential_requested / credential_set /
    # credential_revoked / declassify_asked / endorse_asked), each told to
    # the users with its note; another raises ArgumentError. body: a JSON
    # object. call: the id of the tool call that posts it, when a tool does,
    # so that its tool can find it (DB#events_of_call); the chat is not
    # given it.
    def post_event(kind, body, call: nil)
      raise ArgumentError, "event kind: #{kind}" unless Tools::EVENT_NOTES.key?(kind)
      event = @db.add_event(kind, body, tool_call_id: call)
      @mutex.synchronize { @db.jobs.wake(open, chat: true) }
      @logger&.info("event #{event["id"]} (#{kind}) posted")
      @on_input.call
      event
    end

    # The users choose for the chat's ask_choice (the call the chat waits
    # on: Records.waiting_call, that they have neither written nor chosen
    # after): that they did is kept in the chat as a user record with
    # nothing said (Records.act?), and the chat is woken. The call's result
    # is its tool's to give from it (Tools#choice_resumed). choice: the
    # name of one of its options. Returns the record; Error when the chat
    # is not waiting for this call, or there is no such option.
    def choose(tool_call_id, choice, user_id: nil, speaker_name: nil)
      rec = @mutex.synchronize do
        session = current or raise Error, "the chat is not waiting for a choice"
        records = @db.session_records([session])
        call = Records.waiting_call(records)
        call = nil unless call && call["id"] == tool_call_id.to_s && call.dig("function", "name") == "ask_choice"
        raise Error, "the chat is not waiting for this choice" unless call && !Tools.answered_after?(records, call)
        names = Array(call.dig("function", "arguments", "options")).filter_map { _1["name"] if _1.is_a?(Hash) }
        raise NoOption, "there is no option #{choice.to_s.inspect}" unless names.include?(choice.to_s)
        r = @db.add_record(session_id: session, role: "user", content: "", user_id: user_id, speaker_name: speaker_name,
                           hidden_from_models: { "call" => call["id"], "response" => { "fields" => { "option" => choice.to_s } } })
        @db.jobs.wake(session, chat: true)
        r
      end
      @logger&.info("choice #{tool_call_id}: #{choice} by #{speaker_name}")
      publish(rec)
      @on_input.call
      rec
    end

    # What the users did for a call that waits for them, a task's or the
    # chat's (not ask_choice: choose), as its tool allowed it
    # (Tools#declassify_answer, Tools#endorse_answer): kept in the chat as
    # a user record with nothing said (Records.act?): in the call's own
    # session when it is the chat's, else in the chat alive now. The
    # call's session is woken; its result is its tool's resume's to give.
    # call: as DB#tool_call gives it.
    # response: a Response (Tools.response). Returns the record.
    def respond(call, response, speaker_name: nil, user_id: nil)
      raise Error, "there is no such call" unless call
      session = call["session_id"]
      chat = @db.chat_session?(session)
      rec = @mutex.synchronize do
        r = @db.add_record(session_id: chat ? session : open, role: "user", content: "", speaker_name: speaker_name, user_id: user_id,
                           hidden_from_models: { "call" => call["id"], "response" => response })
        @db.jobs.wake(session, chat: chat)
        r
      end
      @logger&.info("response to #{call["id"]} by #{speaker_name}")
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
