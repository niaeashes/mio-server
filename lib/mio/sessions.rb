require "time"

module Mio
  # LLM sessions: one session is one continuous history sent to a model,
  # made of records (Records). What is logged and inferred for it carries
  # its id (Logs, Inferences).
  #
  # A session is only an id (DB#new_session); what there is to know of
  # one is in its records, and in its task when it is a task's.
  # - a task's: the task is given one when it is made (tasks.session_id). It
  #   starts from its input (its first record) and goes on until the task
  #   ends. It belongs under the session the task was asked in (parent).
  # - the chat's: every session that is no task's. The user's chat lives on
  #   in one (Chats), and its life is gap_minutes from the last thing said:
  #   the user's chat is one endless conversation with no natural breaks,
  #   so it is cut by time.
  #
  # A chat session that turns out to continue the one before can be joined
  # to it (join_previous_session): from then on it continues that one, and
  # the model sees that one's records first. Only the one just before, and
  # only once; nothing is moved. That it was joined is in the audit
  # (session_joined, with the session it continues).
  class Sessions
    DEFAULT_GAP_MINUTES = 60
    TITLE_CHARS = 120
    # How join_previous_session's result begins when it joined (only what
    # the model is told: nothing reads it back).
    JOINED = "Joined the previous session"

    attr_reader :gap_minutes

    def initialize(db:, gap_minutes: DEFAULT_GAP_MINUTES)
      @db = db
      @gap_minutes = gap_minutes
    end

    # The sessions whose records the model sees, oldest first: the ones this
    # one continues, then itself.
    def chain(id)
      ids = []
      while id && !ids.include?(id)
        ids.unshift(id)
        id = @db.session_continues(id)
      end
      ids
    end

    # The chat session this one may be joined to ({id, started_at}), or nil:
    # this one is a chat session that continues none and that none
    # continues, and there is one before it.
    def joinable_previous(session_id)
      return nil unless session_id && @db.chat_session?(session_id)
      return nil if @db.session_continues(session_id) || @db.continued?(session_id)
      @db.previous_chat_session(session_id)
    end

    # Joins this one to the one before it, if it may be: => that one
    # ({id, started_at}), or nil. The model's window then starts again
    # from the start of the chain (Agent cuts it back to the budget if it
    # is too long).
    def join_previous(session_id)
      @db.atomically do
        prev = joinable_previous(session_id) or next nil
        Audit.record(@db, "session_joined", { "previous" => prev["id"] }, session: session_id)
        prev
      end
    end

    # The session a task's session belongs under: the one the task was
    # asked in.
    def parent(task) = task&.dig("origin_session")

    # For the log: each session among `ids` that is known, newest first,
    # with what ran in it (kind: chat, or task), what started it
    # (title: the chat's first user message; a task's: what the task is
    # about), the session it belongs under, and when it started and when
    # its last record was written (a task's: or when it ended).
    def summaries(ids)
      @db.session_summaries(ids).map do |s|
        task = s["task"]
        { "id" => s["id"], "kind" => task ? "task" : "chat", "started_at" => s["started_at"], "ended_at" => s["ended_at"],
          "parent_id" => parent(task), "title" => title(s["id"], task)&.slice(0, TITLE_CHARS) }
      end
    end

    private

    def title(id, task) = task ? Tasks.question(task) : @db.first_said(id, user: true)&.dig("content")
  end
end
