require "logger"
require_relative "mio/config"
require_relative "mio/db"
require_relative "mio/audit"
require_relative "mio/urls"
require_relative "mio/persona"
require_relative "mio/openai_compatible"
require_relative "mio/credentials"
require_relative "mio/http_toolset"
require_relative "mio/mcp_toolset"
require_relative "mio/toolset_store"
require_relative "mio/web"
require_relative "mio/tools"
require_relative "mio/inferences"
require_relative "mio/logs"
require_relative "mio/sessions"
require_relative "mio/chats"
require_relative "mio/privacy"
require_relative "mio/declassify"
require_relative "mio/web_tools"
require_relative "mio/mindsets"
require_relative "mio/mindset_store"
require_relative "mio/recipes"
require_relative "mio/router"
require_relative "mio/endorse"
require_relative "mio/setup"
require_relative "mio/documents"
require_relative "mio/tasks"
require_relative "mio/status"
require_relative "mio/agent"
require_relative "mio/prompts"
require_relative "mio/hub"
require_relative "mio/worker"
require_relative "mio/auth"
require_relative "mio/app"

module Mio
  # Wires everything together and starts the workers (mio.yml workers; a
  # job's priority decides which may run it). Returns the Rack app.
  #
  # Every job runs with its Mindset (Agent, run by a Worker), which is the
  # boundary: what it sees, the tools it has (the history and the persona
  # for the chat; the Web for a task's), the endpoint it infers with (its
  # llm, else agent.llm). A task's job sees its task only.
  # Every inference is recorded (Inferences::Meter), and so is every log
  # line from the DB on (Logs::Recorder).
  def self.boot(config: nil, logger: Logger.new($stdout))
    config ||= Config.load(logger: logger)
    ENV["TZ"] = config.time_zone
    db = DB.new(config.db_path)
    logger = Logs::Recorder.new(logger, db: db, keep_days: config.log_keep_days)
    logger.warn("db: made by an older version, so set aside as #{db.set_aside}; started a new one") if db.set_aside
    # HTTP APIs and MCP servers the user added (the assistant saves them as
    # a recipe says). Read afresh where used, so a change applies without a
    # restart.
    toolsets = HTTPToolset::Store.new(config.toolsets_dir, builtin_tools: Tool.names)
    logger.info("toolsets: #{config.toolsets_dir}")
    # Entered by the user in the app, used only as the slots say.
    credentials = Credentials::Store.new(db: db, slots: -> { toolsets.active_all.filter_map(&:slot) }, logger: logger,
                                         cipher: Credentials::Cipher.load(env: ENV, path: config.credentials_key_path, logger: logger))
    persona = Persona.load(config.persona_path)
    logger.info("persona: #{File.file?(config.persona_path) ? config.persona_path : "none (no #{config.persona_path})"}")
    hub = Hub.new
    documents = Documents.new(config.documents_dir)
    logger.info("documents: #{config.documents_dir}")
    logger.info("agent.llm (the chat, and any Mindset that names none): #{config.agent_llm}")
    llm = Inferences::Meter.new(self.llm(config.llm(config.agent_llm), logger: logger), db: db, name: config.agent_llm, logger: logger)
    # The endpoints a Mindset may name, by name; without one, agent.llm.
    llms = Hash.new do |h, name|
      h[name] = Inferences::Meter.new(self.llm(config.llm(name), logger: logger), db: db, name: name, logger: logger)
    end
    llms[config.agent_llm] = llm
    llm_for = ->(mindset) { llms[mindset.llm || config.agent_llm] }

    # --- the Web (web_fetch) ---
    fetcher = Fetcher.new(runtime: config.container_runtime, image: config.fetcher_image,
                          max_chars: config.fetch_max_chars, timeout: config.fetch_timeout, logger: logger)

    # --- jobs (in memory: db.jobs) ---
    # The LLM sessions: a task's own, or the chat's, cut by time.
    sessions = Sessions.new(db: db, gap_minutes: config.session_gap_minutes)
    # The user's chat: one session that lives on; messages and events go to it.
    chats = Chats.new(db: db, sessions: sessions, hub: hub, logger: logger)
    privacy = Privacy.new(path: config.private_terms_path, db: db)
    # Made, changed and removed by the user (in the app); the candidates
    # for every job but the chat. The defaults the first time.
    mindsets = Mindsets::Store.new(config.mindsets_dir, llms: config.llms.to_h { [_1.name, _1.data] }, default_llm: config.agent_llm,
                                   privacy: privacy,
                                   toolsets: -> { toolsets.active_all.to_h { [_1.name, _1.toolset] } })
    # Moves the Mindsets' status after their toolsets'; gives a setup
    # waiting for a key what became of it.
    setup = Setup.new(db: db, toolsets: toolsets, credentials: credentials, mindsets: mindsets, chats: chats, logger: logger)
    logger.info("mindsets: #{config.mindsets_dir}#{" (started with the defaults)" if mindsets.seed}")
    desk = TaskDesk.new(db: db, logger: logger, privacy: privacy, lanes: config.workers.count { _1.include?("middle") })
    tools = Tools.new(db: db, assistant_name: persona.name, task_desk: desk, documents: documents,
                      sessions: sessions, mindsets: mindsets, credentials: credentials, chats: chats, toolsets: toolsets, setup: setup)

    # A fresh Agent per job: nothing carries over. The user's toolsets as
    # they are now.
    factory = lambda do |on_status, on_record|
      http = toolsets.active_all.to_h { [_1.name, _1.client(credentials: credentials)] }
      Agent.new(db: db, llm: llm_for, tools: tools, persona: persona, config: config, logger: logger, on_status: on_status,
                on_record: on_record, sessions: sessions, web: WebTools.new(http: http, fetcher: fetcher))
    end
    # Chooses the Mindset of every job but the chat, on the router's
    # endpoint; proposes a recipe when none fits.
    router = Router.new(llm: llm_for, tools: tools, logger: logger)
    workers = config.workers.each_with_index.map do |takes, i|
      logger.info("worker-#{i + 1}: takes #{takes.join(", ")}")
      Worker.new(db: db, agent_factory: factory, hub: hub, logger: logger, chats: chats,
                 takes: takes, mindsets: mindsets, router: router, name: "worker-#{i + 1}")
    end
    worker = Workers.new(workers, db: db, hub: hub, chats: chats).start
    wake = lambda do
      worker.wake
      worker.publish_status
    end
    chats.on_input = wake
    desk.on_queued = wake
    setup.on_wake = wake

    # The services' own usage pages (llms.<name>.usage): links for the app.
    usage_links = config.llms.filter_map { { "llm" => _1.name, "url" => _1.usage } if _1.usage }
    auth = Auth.new(db: db, origin: config.auth_origin, client_tokens: Auth.client_tokens?)
    logger.info("sign-in: passkeys at #{auth.origin}")
    logger.warn("sign-in: #{Auth::DEBUG_ENV}=1, so client tokens (bin/client) sign in without a passkey") if auth.client_tokens?
    App.new(db: db, hub: hub, worker: worker, persona: persona, documents: documents, chats: chats,
            sessions: sessions, usage_links: usage_links, auth: auth, logger: logger,
            mindsets: mindsets, credentials: credentials, toolsets: toolsets, setup: setup)
  end

  # Build one inference client from a named Config::LLM. It answers
  # chat(messages:, tools:, think:). Never logs the key.
  def self.llm(config, logger: nil)
    logger&.info("llm: name=#{config.name} url=#{config.url} model=#{config.model}")
    OpenAICompatible.new(url: config.url, api_key: config.api_key, model: config.model,
                         timeout: config.timeout, reasoning_effort: config.reasoning_effort,
                         rewrite_reasoning_effort: config.rewrite_reasoning_effort,
                         prices: config.prices, logger: logger)
  end
end
