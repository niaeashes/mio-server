require "time"

module Mio
  # LLM sessions: one session is one continuous history sent to a model.
  # Every job runs in one (jobs.session), set when it starts and kept when
  # it resumes; what is logged during the job belongs to it (Logs).
  #
  # A session's kind says what its jobs are: chat; for any other inside
  # job, what its answer is for (reply / verdict); for an outside job, the
  # Mindset it went to (e.g. research).
  # - every kind but chat: one job is one session. It starts from nothing
  #   (its input) and ends with the job. A job for a task names the session
  #   the task was asked in (parent_id). The inside's ones read the latest
  #   chat session's history as their preface.
  # - chat: the family's chat is one endless conversation with no natural
  #   breaks, so it is cut by time: a family message more than gap_minutes
  #   after the chat message before it starts a new chat session, whose
  #   history begins with it (start_message_id). The model sees only the
  #   current chat session (Agent#history_window); older turns stay
  #   reachable with read_history / search_history.
  #
  # A chat session that turns out to continue the one before can be joined
  # into it (join_previous_session, chat jobs only): only into the one just
  # before, and only once per break; a session that something was joined
  # into has already had its chance (its own break was judged when it
  # started), so it cannot be joined further back. Joining moves the jobs
  # and log lines to the earlier session; the joined one stays as a record
  # (joined_into).
  class Sessions
    DEFAULT_GAP_MINUTES = 60
    TITLE_CHARS = 120

    attr_reader :gap_minutes

    def initialize(db:, gap_minutes: DEFAULT_GAP_MINUTES)
      @db = db
      @gap_minutes = gap_minutes
    end

    # The session the job runs in: the one it has, or a new or current one,
    # saved on the job.
    def for_job(job)
      return job["session"] if job["session"]
      task_id = DB.task_id(job["payload"])
      inside = Mindsets::INSIDE.key?(job["mindset"] || Mindsets::ASSISTANT.name)
      id = if job["message_id"].to_i.positive? then chat_session_for(@db.message(job["message_id"]))
           else @db.add_session(kind: inside ? job["answer_as"] || "reply" : job["mindset"],
                                parent_id: task_id && @db.task_origin_session(task_id))["id"]
           end
      @db.set_job_session(job["id"], id)
      id
    end

    # The chat session that `message` (a family message) belongs to.
    def chat_session_for(message)
      latest = @db.latest_chat_session
      before = message && @db.last_chat_message_before(message["id"])
      continues = before && Time.iso8601(message["created_at"]) - Time.iso8601(before["created_at"]) < @gap_minutes * 60
      # The latest one also when it starts with this very message.
      return latest["id"] if latest && (continues || latest["start_message_id"].to_i >= message["id"])
      # The first chat session of a database from before sessions keeps the
      # history the model was already seeing.
      start = continues ? [@db.meta(Agent::WINDOW_META_KEY).to_i, message["id"]].min : message&.dig("id")
      @db.add_session(kind: "chat", start_message_id: start)["id"]
    end

    # The chat session this one may be joined into, or nil: this one is a
    # chat session not joined and not joined into, and there is one before.
    def joinable_previous(session_id)
      s = session_id && @db.session(session_id)
      return nil unless s && s["kind"] == "chat" && s["joined_into"].nil?
      return nil if @db.session_absorbed?(s["id"])
      @db.previous_chat_session(s["id"])
    end

    # Joins the session into the one before; returns that one, or nil.
    # The history window then starts where it starts (Agent#history_window
    # cuts it back to the budget again if it is too long).
    def join_previous(session_id)
      prev = joinable_previous(session_id) or return nil
      @db.join_session(session_id, into: prev["id"])
      @db.set_meta(Agent::WINDOW_META_KEY, prev["start_message_id"].to_i)
      prev
    end

    # The session a joined one went into (itself if not joined).
    def resolve(id)
      seen = []
      while id && (s = @db.session(id)) && s["joined_into"] && !seen.include?(id)
        seen << id
        id = s["joined_into"]
      end
      id
    end

    # For the log: each session, newest first, with what started it (title:
    # chat: the first family message; a task's job: what the task is about)
    # and when its last job ended.
    def summaries(ids)
      @db.sessions_with_jobs(ids).map do |s|
        job = s.delete("first_job")
        s.slice("id", "kind", "started_at", "ended_at", "parent_id").merge("title" => title(s["kind"], job)&.slice(0, TITLE_CHARS))
      end
    end

    private

    def title(kind, job)
      return nil unless job
      case kind
      when "chat" then @db.message(job["message_id"])&.dig("content")
      else
        task = (id = DB.task_id(job["payload"])) && @db.task(id)
        task && Tasks.question(task)
      end
    end
  end
end
