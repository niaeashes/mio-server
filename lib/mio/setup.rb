module Mio
  # What code decides about setting Mio up, rather than a model: whether
  # a toolset works, and so whether a Mindset that uses it can be used
  # (its status: Mindsets::Store), and what a setup that waits for a key
  # (request_credential) is told when the user enters it or will not.
  #
  # A toolset is checked when it is saved and its key is set (or it needs
  # none), and when its key is entered: an MCP toolset by listing its
  # tools (they are pinned: HTTPToolset::Store#pin_tools), an HTTP one by
  # the call its file names (check:; without one, nothing is called). How
  # it went is kept in its file (HTTPToolset::Store#record_check), and
  # the Mindsets that name it are moved to ready or pending by it.
  #
  # A task's job that asked for a key waits (Tools::AWAIT) without holding
  # a worker. When the user enters the key, the result of the check is
  # that call's result, and the job is queued to go on; when they will not
  # enter it (the card's button), so is that. So the setup task ends only
  # once it is known whether the key works, and what it says matches the
  # Mindsets' status.
  class Setup
    # How a toolset's check went. error: why it does not work; nil: it does.
    Check = Data.define(:toolset, :error) do
      def ok? = error.nil?
    end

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

    # Why a Mindset being saved cannot be used yet, or nil when every
    # toolset it names works (Mindsets::Store#readiness). A toolset not
    # checked since it was saved is checked now.
    def readiness(m) = m.toolsets.lazy.filter_map { toolset_why(_1.name) }.first

    # Why the toolset cannot be used yet, or nil: its key, then how its
    # last check went (checked now if it was not since it was saved).
    # Without toolsets to look in, nothing can be told: nil.
    def toolset_why(name)
      return nil unless @toolsets
      d = @toolsets.active(name) or return "toolset #{name} is not there"
      if d.slot && (state = @credentials.state(d.slot.name)) != "set"
        return Mindsets.key_missing(d.slot.name, state)
      end
      recorded = @toolsets.check_of(name)
      recorded ? recorded["check_error"] : check(d).error
    end

    # Runs a toolset's check and keeps how it went. => Check
    def check(d)
      error = begin
        run_check(d)
        nil
      rescue StandardError => e
        failure(d, e)
      end
      @toolsets.record_check(d.name, error)
      @logger&.info("toolset #{d.name}: #{error ? "check failed: #{error}" : "check passed"}")
      Check.new(toolset: d.name, error: error)
    end

    # The Mindsets that name the toolset: each ready when every toolset it
    # names works, else pending with why. One that fails its checks is
    # left as it is (its error says enough). => {name => why or nil}
    def refresh(toolset)
      return {} unless @mindsets
      @mindsets.using(toolset).each_with_object({}) do |name, out|
        m = @mindsets.get(name) or next
        why = m.toolsets.lazy.filter_map { toolset_why(_1.name) }.first
        @mindsets.set_status(name, why)
        out[name] = why
      end
    end

    # A toolset was saved (save_toolset): what was checked is gone, so it is
    # checked again now when its key is set (or it needs none), and the
    # Mindsets that name it follow. => the toolset as it is now (an MCP
    # toolset's tools pinned), or nil.
    def toolset_saved(name)
      d = @toolsets.active(name) or return nil
      check(d) if !d.slot || @credentials.usable?(d.slot.name)
      refresh(name)
      @toolsets.active(name)
    end

    # The user entered a key (the app): its toolset is checked, the
    # Mindsets that name it follow, a setup waiting for it goes on with how
    # it went, and the chat hears of it. => Check, or nil when no toolset
    # uses the key.
    def key_entered(name, by: nil)
      d = toolset_of(name)
      result = d && check(d)
      ready = d ? refresh(d.name) : {}
      tasks = resume(name, entered_text(name, by, result, ready))
      @chats&.post_event("credential_set", { "credential" => name, "by" => by, "works" => result&.ok?,
                                             "why_not" => result&.error, "task" => tasks.first }.compact)
      result
    end

    # The user removed a key (the app): what needs it is pending again.
    def key_removed(name, by: nil)
      d = toolset_of(name)
      refresh(d.name) if d
      @chats&.post_event("credential_revoked", { "credential" => name, "by" => by }.compact)
    end

    # The user will not enter the key asked for (the card's button): a setup
    # waiting for it is told so and goes on. False when it was not asked
    # for.
    def key_declined(name, by: nil)
      return false unless @credentials.decline(name)
      d = toolset_of(name)
      refresh(d.name) if d
      resume(name, "#{by || "The user"} chose not to enter the key #{name}. What needs it cannot be used.\n" +
                   Tools.in_answer("say it was not set up, as no key was entered, and what is left undone. " \
                                   "Do not ask for the key again."))
      true
    end

    private

    # The active toolset whose key this is (a slot is named after its toolset).
    def toolset_of(name) = Array(@toolsets&.active_all).find { _1.slot&.name == name }

    def run_check(d)
      if d.is_a?(MCPToolset)
        pinned = @toolsets.pin_tools(d.name, credentials: @credentials)
        raise HTTPToolset::Error, "the server listed no tools" if pinned.tools.empty?
      elsif (c = d.check)
        d.client(credentials: @credentials).call(c["tool"], c["args"])
      end
    end

    # Why it does not work, in words the users can be told: a key the
    # service refused, or what went wrong.
    def failure(d, e)
      message = e.message.to_s.gsub(/\s+/, " ")[0, 200]
      code = message[/HTTP (401|403)\b/, 1]
      return "the key #{d.slot.name} was not accepted (HTTP #{code})" if code && d.slot
      "toolset #{d.name} did not work: #{message}"
    end

    # What a setup that waits for the key is told when it was entered.
    def entered_text(name, by, result, ready)
      who = by || "The user"
      if result.nil?
        "#{who} entered the key #{name}.\n" + Tools.in_answer("say the key was entered.")
      elsif result.ok?
        usable = ready.select { |_, why| why.nil? }.keys
        "#{who} entered the key #{name}, and it works: toolset #{result.toolset} was checked with it. " \
          "#{usable.empty? ? "" : "Ready to be used now: #{usable.join(", ")}."}\n" +
          Tools.in_answer("say it is set up, and what Mio can do now (as the descriptions of what is ready say). " \
                          "Do not ask for the key again.")
      else
        "#{who} entered the key #{name}, but it does not work: #{result.error}. What needs it cannot be used yet.\n" +
          Tools.in_answer("say the key did not work and why, in plain words. If it was not accepted, you may ask for it " \
                          "once more with request_credential; else end with what is left undone.")
      end
    end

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
                       name: "request_credential", content: text)
        @db.wake_job(job["id"])
        @logger&.info("job #{job["id"]}: the key #{name} came; it goes on")
        DB.task_id(job["payload"])
      end
      @on_wake.call unless tasks.empty?
      tasks
    end
  end
end
