require "time"

module Mio
  # LLM sessions: one session is one continuous history sent to a model,
  # made of records (Records). Every job runs in one (jobs.session); what
  # is logged during the job belongs to it (Logs).
  #
  # A session is only an id that records and log lines belong to; what
  # runs in it is its job's (the Mindset decides).
  # - any job but the chat: one job is one session. It starts from its
  #   input (its first record) and ends with the job. A job for a task names
  #   the session the task was asked in (parent_id).
  # - the chat: one chat job lives on in it (Chats), and its life is gap_minutes
  #   from the last thing said: the family's chat is one endless
  #   conversation with no natural breaks, so it is cut by time.
  #
  # A chat session that turns out to continue the one before can be joined
  # to it (join_previous_session): from then on it continues it
  # (sessions.continues), and the model sees that one's records first. Only
  # the one just before, and only once; nothing is moved.
  class Sessions
    DEFAULT_GAP_MINUTES = 60
    TITLE_CHARS = 120

    attr_reader :gap_minutes

    def initialize(db:, gap_minutes: DEFAULT_GAP_MINUTES)
      @db = db
      @gap_minutes = gap_minutes
    end

    # The session the job runs in: the one it has (a chat's is made with
    # it), or a new one of its own, saved on the job.
    def for_job(job)
      return job["session"] if job["session"]
      task_id = DB.task_id(job["payload"])
      id = @db.add_session(parent_id: task_id && @db.task_origin_session(task_id))["id"]
      @db.set_job_session(job["id"], id)
      id
    end

    # The sessions whose records the model sees, oldest first: the ones this
    # one continues, then itself.
    def chain(id)
      ids = []
      while id && !ids.include?(id)
        ids.unshift(id)
        id = @db.session(id)&.dig("continues")
      end
      ids
    end

    # The chat session this one may be joined to, or nil: this one is a
    # chat session that continues none and that none continues, and there
    # is one before it.
    def joinable_previous(session_id)
      s = session_id && @db.session(session_id)
      return nil unless s && s["continues"].nil? && @db.chat_session?(s["id"])
      return nil if @db.continued_by(s["id"])
      @db.previous_chat_session(s["id"])
    end

    # Joins the session to the one before; returns that one, or nil. The
    # model's window then starts again from the start of the chain (Agent
    # cuts it back to the budget if it is too long).
    def join_previous(session_id)
      prev = joinable_previous(session_id) or return nil
      @db.continue_session(session_id, prev["id"])
      prev
    end

    # The session a joined one went into (itself if not joined): older DBs
    # moved a joined session's log lines.
    def resolve(id)
      seen = []
      while id && (s = @db.session(id)) && s["joined_into"] && !seen.include?(id)
        seen << id
        id = s["joined_into"]
      end
      id
    end

    # For the log: each session, newest first, with what ran in it (kind:
    # chat, or job), what started it (title: the chat's first family
    # message; a task's job: what the task is about) and when its last job
    # ended.
    def summaries(ids)
      @db.sessions_with_jobs(ids).map do |s|
        job = s.delete("first_job")
        chat = job && job["mindset"] == Mindsets::CHAT.name
        { "id" => s["id"], "kind" => chat ? "chat" : "job", "started_at" => s["started_at"], "ended_at" => s["ended_at"],
          "parent_id" => s["parent_id"], "title" => title(s, job, chat)&.slice(0, TITLE_CHARS) }
      end
    end

    private

    def title(session, job, chat)
      return @db.first_said(session["id"], family: true)&.dig("content") if chat
      return nil unless job
      task = (id = DB.task_id(job["payload"])) && @db.task(id)
      task && Tasks.question(task)
    end
  end
end
