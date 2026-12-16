module Mio
  # The bookkeeping of setting Mio up.
  #
  # A toolset is ready once a setup has tried it and found that it works
  # (try_toolset, set_toolset_status): whether it works is the job's
  # judgment, from what the service gave back. Saving it again makes it
  # pending (HTTPToolset::Store). A Mindset follows its toolsets: ready
  # when every one it names is (Mindsets::Store#readiness, and refresh
  # when one changes).
  #
  # A credential is only a secret a toolset's setup uses; nothing about it
  # changes a toolset or a Mindset. A task's job that asked for one
  # (request_credential) waits (Tools::AWAIT) without holding a worker,
  # and what became of the key (entered, declined, removed) is that call's
  # result: the job is queued to go on from it.
  class Setup
    # Who wrote a request_credential's result that tells what the user did
    # (records.speaker): not the call itself.
    SPEAKER = "setup"

    # on_wake: called after a job was queued to go on (wakes the workers).
    attr_writer :on_wake

    # toolsets: an HTTPToolset::Store. credentials: a Credentials::Store.
    # mindsets: a Mindsets::Store; its readiness is set to this one's.
    # chats: the user's chat (Chats), told when a key was entered or removed.
    def initialize(db:, toolsets:, credentials:, mindsets: nil, chats: nil, logger: nil, on_wake: -> {})
      @db = db
      @toolsets = toolsets
      @credentials = credentials
      @mindsets = mindsets
      @chats = chats
      @logger = logger
      @on_wake = on_wake
      @mindsets.readiness = method(:readiness) if @mindsets
    end

    # Why a Mindset cannot be used yet, or nil when every toolset it names
    # is ready (Mindsets::Store#readiness).
    def readiness(m) = m.toolsets.lazy.filter_map { toolset_why(_1.name) }.first

    # Why the toolset cannot be used yet, or nil when it is ready. Without
    # toolsets to look in, nothing can be told: nil.
    def toolset_why(name)
      return nil unless @toolsets
      why = @toolsets.pending_why(name) or return nil
      why.start_with?("toolset ") ? why : "toolset #{name} is not ready: #{why}"
    end

    # The Mindsets that name the toolset follow it: each ready when every
    # toolset it names is, else pending with why. One that fails its checks
    # is left as it is (its error says enough). => {name => why or nil}
    def refresh(toolset)
      return {} unless @mindsets
      @mindsets.using(toolset).each_with_object({}) do |name, out|
        m = @mindsets.get(name) or next
        why = readiness(m)
        @mindsets.set_status(name, why)
        out[name] = why
      end
    end

    # A toolset was saved (save_toolset, or approved in the app): it is
    # pending until it is tried again, and its Mindsets follow.
    def toolset_saved(name) = refresh(name)

    # A toolset was tried and judged (set_toolset_status): why nil when it
    # works. Its Mindsets follow. => {Mindset name => why or nil}
    def toolset_judged(name, why)
      @toolsets.set_status(name, why)
      @logger&.info("toolset #{name}: #{why ? "pending (#{why})" : "ready"}")
      refresh(name)
    end

    # The user entered a key (the app): a setup waiting for it goes on, and
    # the chat hears of it.
    def key_entered(name, by: nil)
      resume(name, "#{by || "The user"} entered the key #{name}.\n" +
                   Tools.in_answer("say whether what needs it works only from what you found by trying it."))
      @chats&.post_event("credential_set", { "credential" => name, "by" => by }.compact)
    end

    # The user removed a key (the app): a setup waiting for it goes on, and
    # the chat hears of it.
    def key_removed(name, by: nil)
      resume(name, "#{by || "The user"} removed the key #{name}.\n" +
                   Tools.in_answer("say it was not set up, as the key was removed, and what is left undone."))
      @chats&.post_event("credential_revoked", { "credential" => name, "by" => by }.compact)
    end

    # The user will not enter the key asked for (the card's button): a setup
    # waiting for it goes on. False when it was not asked for.
    def key_declined(name, by: nil)
      return false unless @credentials.decline(name, by: by)
      resume(name, "#{by || "The user"} chose not to enter the key #{name}.\n" +
                   Tools.in_answer("say it was not set up, as no key was entered, and what is left undone. " \
                                   "Do not ask for the key again."))
      true
    end

    private

    # Gives `text` as the result of every request_credential for this key
    # that a task's job waits on, and queues those jobs to go on. => the
    # ids of their tasks.
    def resume(name, text)
      tasks = @db.open_task_jobs.filter_map do |job|
        next unless job["session"]
        call = Records.awaited_call(@db.session_records([job["session"]]))
        next unless call&.dig("function", "name") == "request_credential" &&
                    call.dig("function", "arguments", "name").to_s.strip == name
        @db.add_record(session_id: job["session"], job_id: job["id"], role: "tool", tool_call_id: call["id"],
                       name: "request_credential", content: text, speaker: SPEAKER)
        @db.wake_job(job["id"])
        @logger&.info("job #{job["id"]}: what became of the key #{name} is its result; it goes on")
        DB.task_id(job["payload"])
      end
      @on_wake.call unless tasks.empty?
      tasks
    end
  end
end
