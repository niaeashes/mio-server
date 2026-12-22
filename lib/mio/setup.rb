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
  # like one that asked the users a question: the chat hears that a key
  # was entered (an event, with the calls that asked for it) and gives
  # each its answer (answer_task); its call's tool tells it from that and
  # from whether the key is there.
  class Setup
    # toolsets: an HTTPToolset::Store. credentials: a Credentials::Store.
    # mindsets: a Mindsets::Store; its readiness is set to this one's.
    # chats: the user's chat (Chats), told when a key was entered or removed.
    def initialize(db:, toolsets:, credentials:, mindsets: nil, chats: nil, logger: nil)
      @db = db
      @toolsets = toolsets
      @credentials = credentials
      @mindsets = mindsets
      @chats = chats
      @logger = logger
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

    # The user entered a key (the app): the chat hears of it, with the
    # calls that asked for it, to give them their answer.
    def key_entered(name, by: nil)
      @chats&.post_event("credential_set", { "credential" => name, "by" => by, "calls" => @credentials.asked_by(name) }.compact)
    end

    # The user removed a key (the app): the chat hears of it.
    def key_removed(name, by: nil)
      @chats&.post_event("credential_revoked", { "credential" => name, "by" => by }.compact)
    end
  end
end
