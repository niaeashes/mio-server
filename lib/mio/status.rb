require "time"

module Mio
  # What the status tool returns: how jobs, tasks, documents, mindsets,
  # toolsets and credentials stand, in one call. Read only, so any job may
  # call it. What keeps growing (jobs, documents, mindsets, credentials) is
  # given as counts only; nothing of a single job or document is shown,
  # and the Mindsets are read with read_mindsets (Status.mindsets). Never
  # cut: what is in it is all there.
  class Status
    ACTIVE_TASKS = 10
    ENDED_TASKS = 5
    ENDED_SECONDS = 86_400
    ERROR_CHARS = 80
    QUESTION_CHARS = 80

    # mindsets: a Mindsets::Store. credentials: a Credentials::Store.
    # toolsets: an HTTPToolset::Store.
    def initialize(db:, documents: nil, mindsets: nil, credentials: nil, toolsets: nil, clock: -> { Time.now })
      @db = db
      @toolsets = toolsets
      @mindsets = mindsets
      @credentials = credentials
      @documents = documents
      @clock = clock
    end

    def text = [jobs, tasks, documents, mindsets, toolsets, credentials].compact.join("\n\n")

    # The Store's Mindsets (the built-in ones are not listed), each with
    # its description in full: what tasks can do now (read_mindsets).
    def self.mindsets(store)
      list = store.list
      return "There are no Mindsets: no task can be carried out until one is added." if list.empty?
      lines = list.map do |m|
        state = if m["error"] then "cannot be used: #{cut(m["error"], ERROR_CHARS)}"
                elsif m["pending"] then "not usable yet: #{cut(m["pending"], ERROR_CHARS)}"
                else "usable"
                end
        "- #{m["name"]} (#{state}): #{cut(m["description"], Mindsets::Store::MAX_DESCRIPTION_CHARS)}"
      end
      "Mindsets (what tasks can do now: when a task starts, a usable one it fits is chosen for it; " \
        "one not usable yet can do nothing until what it waits for is done):\n#{lines.join("\n")}"
    end

    def self.at(iso) = iso ? Time.iso8601(iso).localtime.strftime("%-m/%-d %H:%M") : "?"

    def self.cut(text, max)
      text = text.to_s.gsub(/\s+/, " ").strip
      text.length > max ? "#{text[0, max]}…" : text
    end

    private

    def since = (@clock.call - ENDED_SECONDS).iso8601(3)

    def jobs
      c = @db.job_counts(since: since)
      "# Jobs\n#{c["running"]} running, #{c["queued"]} queued, #{c["failed"]} failed in the last 24 hours"
    end

    def tasks
      active = @db.active_tasks(limit: ACTIVE_TASKS)
      ended = @db.ended_tasks(since: since, limit: ENDED_TASKS)
      lines = ["# Tasks"]
      lines << (active.empty? ? "Nothing in progress" : "In progress (#{active.size}):")
      lines.concat(active.map { task_line(_1) })
      unless ended.empty?
        lines << "Finished in the last 24 hours (newest first):"
        lines.concat(ended.map { task_line(_1) })
      end
      lines.join("\n")
    end

    # "- #3 external queued "…" (requested at 12/13 14:03)"
    def task_line(t)
      what = if t["content"]
               Tasks.describe(t["content"])
             else
               "#{Tasks.describe(t["proposed"] || {})} (still a proposal; not sent outside)"
             end
      parts = ["##{t["id"]}", t["scope"],
               "#{Tasks::STATUS_WORDS.fetch(t["status"], t["status"])} \"#{self.class.cut(what, QUESTION_CHARS)}\"" \
               " (requested at #{self.class.at(t["created_at"])})"]
      parts << "reason: #{self.class.cut(t["blocked_reason"], ERROR_CHARS)}" if t["blocked_reason"]
      parts << "error: #{self.class.cut(t["error"], ERROR_CHARS)}" if t["error"]
      parts << "mindset: #{t["mindset"]}" if t["mindset"]
      "- #{parts.join(" ")}"
    end

    # Checked ones only: one that is not checked is as good as not there.
    def documents
      return "# Documents\n(not available)" unless @documents
      "# Documents\n#{@documents.count("checked")} checked"
    end

    # Counts only (read_mindsets lists them); nothing when there is no store.
    def mindsets
      return nil unless @mindsets
      list = @mindsets.list
      return "# Mindsets\nnone: no task can be carried out until one is added" if list.empty?
      broken = list.count { _1["error"] }
      pending = list.count { !_1["error"] && _1["pending"] }
      "# Mindsets (read them with read_mindsets)\n#{list.size - broken - pending} usable" \
        "#{", #{pending} not usable yet" if pending.positive?}#{", #{broken} cannot be used" if broken.positive?}"
    end

    # The user's HTTP toolsets (HTTPToolset::Store); nothing when there is no store.
    def toolsets
      return nil unless @toolsets
      list = @toolsets.list
      return "# Toolsets\n(none added; only page reading is built in)" if list.empty?
      lines = list.map do |t|
        state = if t["error"] then "cannot be used: #{self.class.cut(t["error"], ERROR_CHARS)}"
                elsif t["state"] == "proposed" then "waiting for a user's approval"
                elsif t["check_error"] then "active; does not work: #{self.class.cut(t["check_error"], ERROR_CHARS)}"
                elsif t["checked_at"] then "active; works"
                else "active"
                end
        "- #{t["name"]} (#{state}#{"; tools: #{t["tools"].join(", ")}" if t["tools"]}#{credential_of(t)}): #{self.class.cut(t["description"], QUESTION_CHARS)}"
      end
      "# Toolsets (an active one can be named in a mindset's toolsets)\n#{lines.join("\n")}"
    end

    CREDENTIAL_WORDS = { "none" => "not set", "requested" => "asked for", "set" => "set", "expired" => "expired",
                         "revoked" => "revoked", "declined" => "the user chose not to enter it" }.freeze

    # "; credential: tavily (not set)": the name request_credential takes.
    def credential_of(t)
      return "" unless t["credential"]
      c = credential_rows.find { _1["name"] == t["credential"] }
      "; credential: #{t["credential"]}#{" (#{CREDENTIAL_WORDS.fetch(c["status"], c["status"])})" if c}"
    end

    def credential_rows = @credential_rows ||= @credentials ? @credentials.list : []

    # Counts only; each toolset above names the one it uses. Never a value.
    def credentials
      return nil unless @credentials
      rows = credential_rows
      return "# Credentials\n(no active toolset needs one)" if rows.empty?
      counts = rows.group_by { _1["status"] }.map { |s, r| "#{r.size} #{CREDENTIAL_WORDS.fetch(s, s)}" }
      "# Credentials (ask for one with request_credential)\n#{rows.size} needed by active toolsets: #{counts.join(", ")}"
    end
  end
end
