require "logger"
require_relative "mio/config"
require_relative "mio/db"
require_relative "mio/urls"
require_relative "mio/persona"
require_relative "mio/openai_compatible"
require_relative "mio/credentials"
require_relative "mio/http_toolset"
require_relative "mio/toolset_store"
require_relative "mio/practices"
require_relative "mio/web"
require_relative "mio/tools"
require_relative "mio/inferences"
require_relative "mio/logs"
require_relative "mio/sessions"
require_relative "mio/chats"
require_relative "mio/privacy"
require_relative "mio/research"
require_relative "mio/mindsets"
require_relative "mio/mindset_store"
require_relative "mio/router"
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
  # Inside (Agent, run by a Worker): the DB, history, tasks and persona;
  # infers with agent.llm; no search key, no fetcher.
  # Outside (Research, run by a Worker for a task): the search key and the
  # fetcher; infers with research.llm; sees a task's content only.
  # Every inference is recorded (Inferences::Meter), and so is every log
  # line from the DB on (Logs::Recorder).
  def self.boot(config: nil, logger: Logger.new($stdout))
    config ||= Config.load(logger: logger)
    ENV["TZ"] = config.time_zone
    db = DB.new(config.db_path)
    logger = Logs::Recorder.new(logger, db: db, keep_days: config.log_keep_days)
    # HTTP APIs the family added: proposed by Mio, made active in the app.
    # Read afresh where used, so an approval applies without a restart.
    toolsets = HTTPToolset::Store.new(config.toolsets_dir, reserved: Mindsets::TOOLSETS.map(&:name),
                                      builtin_tools: Mindsets.catalog.map { _1.dig(:function, :name) })
    logger.info("toolsets: #{config.toolsets_dir}")
    # Entered by the family in the app, used only as the slots say.
    credentials = Credentials::Store.new(db: db, slots: -> { toolsets.active_all.filter_map(&:slot) }, logger: logger,
                                         cipher: Credentials::Cipher.load(env: ENV, path: config.credentials_key_path, logger: logger))
    persona = Persona.load(config.persona_path)
    logger.info("persona: #{File.file?(config.persona_path) ? config.persona_path : "none (no #{config.persona_path})"}")
    hub = Hub.new
    documents = Documents.new(config.documents_dir)
    logger.info("documents: #{config.documents_dir}")
    logger.info("inside (agent.llm): #{config.agent_llm}")
    llm = Inferences::Meter.new(self.llm(config.llm(config.agent_llm), logger: logger), db: db, name: config.agent_llm, logger: logger)
    logger.info("outside (research.llm): #{config.research_llm}")
    # The outside's endpoints, by name: research.llm, or the one a defined
    # Mindset names. Used by tasks' outside jobs only.
    outside_llms = Hash.new do |h, name|
      h[name] = Inferences::Meter.new(self.llm(config.llm(name), logger: logger), db: db, name: name, logger: logger)
    end
    outside_llms[config.research_llm] # made now, so that it is logged at startup

    # --- outside ---
    fetcher = Fetcher.new(runtime: config.container_runtime, image: config.fetcher_image,
                          max_chars: config.fetch_max_chars, timeout: config.fetch_timeout, logger: logger)

    # --- inside ---
    # Which LLM session each job runs in; chat sessions are cut by time.
    sessions = Sessions.new(db: db, gap_minutes: config.session_gap_minutes)
    # The family's chat: one job that lives on; messages and events go to it.
    chats = Chats.new(db: db, sessions: sessions, hub: hub, logger: logger)
    rules = Privacy::Rules.new(path: config.private_terms_path, db: db)
    cleanser = Privacy::Cleanser.new(rules: rules, llm: llm, logger: logger)
    # Proposed by Mio, made active by the family (in the app).
    mindsets = Mindsets::Store.new(config.mindsets_dir, llms: config.llms.to_h { [_1.name, _1.data] }, rules: rules,
                                   definable: -> { Mindsets::DEFINABLE.merge(toolsets.active_all.to_h { [_1.name, _1.toolset] }) })
    logger.info("mindsets: #{config.mindsets_dir}")
    desk = TaskDesk.new(db: db, cleanser: cleanser, logger: logger)
    tools = Tools.new(db: db, assistant_name: persona.name, task_desk: desk, documents: documents,
                      sessions: sessions, mindsets: mindsets, credentials: credentials, toolsets: toolsets)

    factory = lambda do |on_status, on_record|
      Agent.new(db: db, llm: llm, tools: tools, persona: persona, config: config, logger: logger, on_status: on_status,
                on_record: on_record, sessions: sessions)
    end
    # A fresh Research per task: nothing carries over. The family's toolsets
    # as they are now.
    research_factory = lambda do |mindset|
      http = toolsets.active_all.to_h { [_1.name, HTTPToolset::Client.new(_1, credentials: credentials)] }
      Research.new(llm: outside_llms[mindset.llm || config.research_llm], http: http, fetcher: fetcher,
                   max_tool_steps: config.research_max_tool_steps, report_chars: config.research_report_chars, logger: logger,
                   mindset: mindset)
    end
    # Chooses a task's Mindset among the outside ones, on the outside's endpoint.
    router = Router.new(llm: ->(m) { outside_llms[m.llm || config.research_llm] }, mindsets: mindsets, logger: logger)
    workers = config.workers.each_with_index.map do |takes, i|
      logger.info("worker-#{i + 1}: takes #{takes.join(", ")}")
      Worker.new(db: db, agent_factory: factory, hub: hub, logger: logger, documents: documents, sessions: sessions, chats: chats,
                 takes: takes, research_factory: research_factory, mindsets: mindsets, router: router, name: "worker-#{i + 1}")
    end
    worker = Workers.new(workers, db: db, hub: hub, chats: chats).start
    wake = lambda do
      worker.wake
      worker.publish_status
    end
    chats.on_input = wake
    desk.on_queued = wake

    # The services' own usage pages (llms.<name>.usage): links for the app.
    usage_links = config.llms.filter_map { { "llm" => _1.name, "url" => _1.usage } if _1.usage }
    auth = Auth.new(db: db, origin: config.auth_origin, client_tokens: Auth.client_tokens?)
    logger.info("sign-in: passkeys at #{auth.origin}")
    logger.warn("sign-in: #{Auth::DEBUG_ENV}=1, so client tokens (bin/client) sign in without a passkey") if auth.client_tokens?
    App.new(db: db, hub: hub, worker: worker, persona: persona, documents: documents, chats: chats,
            sessions: sessions, usage_links: usage_links, auth: auth, logger: logger,
            mindsets: mindsets, credentials: credentials, toolsets: toolsets)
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
