require "logger"
require_relative "mio/config"
require_relative "mio/db"
require_relative "mio/urls"
require_relative "mio/persona"
require_relative "mio/ollama"
require_relative "mio/openai_compatible"
require_relative "mio/credentials"
require_relative "mio/http_toolset"
require_relative "mio/toolset_store"
require_relative "mio/web"
require_relative "mio/tools"
require_relative "mio/inferences"
require_relative "mio/logs"
require_relative "mio/sessions"
require_relative "mio/privacy"
require_relative "mio/research"
require_relative "mio/mindsets"
require_relative "mio/mindset_store"
require_relative "mio/router"
require_relative "mio/documents"
require_relative "mio/tasks"
require_relative "mio/status"
require_relative "mio/agent"
require_relative "mio/hub"
require_relative "mio/worker"
require_relative "mio/heartbeat"
require_relative "mio/reminders"
require_relative "mio/auth"
require_relative "mio/app"

module Mio
  # Wires everything together and starts the workers. Returns the Rack app.
  #
  # Inside (Agent, Worker): the DB, history, heartbeat.md, reminders and
  # persona; infers with agent.llm; no search key, no fetcher.
  # Outside (Research, ResearchWorker's thread): the search key and the
  # fetcher; infers with research.llm; sees a research task's content only.
  # Every inference is recorded (Inferences::Meter), and so is every log
  # line from the DB on (Logs::Recorder).
  def self.boot(config: nil, logger: Logger.new($stdout))
    config ||= Config.load(logger: logger)
    ENV["TZ"] = config.time_zone
    db = DB.new(config.db_path, logger: logger)
    logger = Logs::Recorder.new(logger, db: db, keep_days: config.log_keep_days)
    # HTTP APIs the family added: proposed by Mio, made active in the app.
    # Read afresh where used, so an approval applies without a restart.
    toolsets = HTTPToolset::Store.new(config.toolsets_dir, reserved: Mindsets::TOOLSETS.map(&:name),
                                      builtin_tools: Mindsets.catalog.map { _1.dig(:function, :name) })
    logger.info("toolsets: #{config.toolsets_dir}")
    # Entered by the family in the app, used only as the slots say.
    credentials = Credentials::Store.new(db: db, slots: -> { [*Mindsets::SLOTS, *toolsets.active_all.filter_map(&:slot)] }, logger: logger,
                                         cipher: Credentials::Cipher.load(env: ENV, path: config.credentials_key_path, logger: logger))
    persona = Persona.load(config.persona_path)
    logger.info("persona: #{File.file?(config.persona_path) ? config.persona_path : "none (no #{config.persona_path})"}")
    hub = Hub.new
    documents = Documents.new(config.documents_dir)
    documents.migrate(config.old_reports_dir, logger: logger)
    logger.info("documents: #{config.documents_dir}")
    logger.info("inside (agent.llm): #{config.agent_llm}")
    llm = Inferences::Meter.new(self.llm(config.llm(config.agent_llm), logger: logger), db: db, name: config.agent_llm, logger: logger)
    logger.info("outside (research.llm): #{config.research_llm}")
    # The outside's endpoints, by name: research.llm, or the one a defined
    # Mindset names. Sharing the inside's endpoint (one Ollama, one prompt
    # cache): research waits while the inside has work, so the chat goes
    # first. Used by the research thread only.
    outside_llms = Hash.new do |h, name|
      client = Inferences::Meter.new(self.llm(config.llm(name), logger: logger), db: db, name: name, logger: logger)
      h[name] = name == config.agent_llm ? Research::Gated.new(client, open: -> { !db.busy? }) : client
    end
    outside_llms[config.research_llm] # made now, so that it is logged at startup

    # --- outside ---
    logger.info("search: api=#{config.search_api}")
    # The built-in HTTP toolsets, by name. search.* are tavily's settings.
    builtin_http = {
      "tavily" => HTTPToolset::Client.new(HTTPToolset::TAVILY, credentials: credentials, fallback_key: config.search_api_key,
                                         settings: { max_results: config.search_max_results,
                                                     snippet_chars: config.search_snippet_chars }),
    }
    fetcher = Fetcher.new(runtime: config.container_runtime, image: config.fetcher_image,
                          max_chars: config.fetch_max_chars, timeout: config.fetch_timeout, logger: logger)
    if config.search_api_key.to_s.empty? && !credentials.usable?(HTTPToolset::TAVILY.slot.name)
      logger.warn("the tavily credential is not set (ask Mio for it in the chat); web_search will fail")
    end

    # --- inside ---
    reminders = Reminders.new(db: db)
    # Which LLM session each job runs in; chat sessions are cut by time.
    sessions = Sessions.new(db: db, gap_minutes: config.session_gap_minutes)
    rules = Privacy::Rules.new(path: config.private_terms_path, db: db)
    cleanser = Privacy::Cleanser.new(rules: rules, llm: llm, logger: logger)
    # Proposed by Mio, made active by the family (in the app).
    mindsets = Mindsets::Store.new(config.mindsets_dir, llms: config.llms.to_h { [_1.name, _1.data] }, rules: rules,
                                   definable: -> { Mindsets::DEFINABLE.merge(toolsets.active_all.to_h { [_1.name, _1.toolset] }) })
    logger.info("mindsets: #{config.mindsets_dir}")
    desk = TaskDesk.new(db: db, cleanser: cleanser, hub: hub, logger: logger)
    heartbeat_items = Heartbeat::Items.new(config.heartbeat_path)
    tools = Tools.new(db: db, assistant_name: persona.name, task_desk: desk, documents: documents,
                      heartbeat_items: heartbeat_items, reminders: reminders, sessions: sessions, mindsets: mindsets,
                      credentials: credentials, hub: hub, toolsets: toolsets)

    # heartbeat.md is read for every job, so edits apply without a restart.
    factory = lambda do |on_status|
      Agent.new(db: db, ollama: llm, tools: tools, persona: persona, config: config, logger: logger, on_status: on_status,
                heartbeat: Heartbeat.checklist(config.heartbeat_path), documents: documents, sessions: sessions)
    end
    worker = Worker.new(db: db, agent_factory: factory, hub: hub, persona: persona, logger: logger, documents: documents,
                        sessions: sessions).start

    # A fresh Research per task: nothing carries over. The family's toolsets
    # as they are now.
    research_factory = lambda do |mindset|
      http = builtin_http.merge(toolsets.active_all.to_h { [_1.name, HTTPToolset::Client.new(_1, credentials: credentials)] })
      Research.new(llm: outside_llms[mindset.llm || config.research_llm], http: http, fetcher: fetcher,
                   max_tool_steps: config.research_max_tool_steps, report_chars: config.research_report_chars, logger: logger,
                   mindset: mindset)
    end
    research_worker = ResearchWorker.new(db: db, research_factory: research_factory, documents: documents, logger: logger,
                                         on_report: -> { worker.wake }, on_status: -> { worker.publish_status },
                                         sessions: sessions, mindsets: mindsets,
                                         router: Router.new(llm: outside_llms[Mindsets::ROUTER.llm || config.research_llm], logger: logger)).start
    desk.on_queued = lambda do
      research_worker.wake
      worker.publish_status
    end

    Heartbeat.new(db: db, worker: worker, config: config, logger: logger, reminders: reminders).start
    # The services' own usage pages (llms.<name>.usage): links for the app.
    usage_links = config.llms.filter_map { { "llm" => _1.name, "url" => _1.usage } if _1.usage }
    auth = Auth.new(db: db, origin: config.auth_origin)
    logger.info("sign-in: passkeys at #{auth.origin}")
    App.new(db: db, hub: hub, worker: worker, persona: persona, documents: documents, reminders: reminders,
            heartbeat_items: heartbeat_items, sessions: sessions, usage_links: usage_links, auth: auth, logger: logger,
            mindsets: mindsets, credentials: credentials, toolsets: toolsets)
  end

  # Build one inference client from a named Config::LLM. Both kinds answer
  # chat(messages:, tools:, think:). Never logs the key.
  def self.llm(config, logger: nil)
    logger&.info("llm: name=#{config.name} api=#{config.api} url=#{config.url} model=#{config.model}")
    case config.api
    when "ollama"
      Ollama.new(url: config.url, model: config.model, num_ctx: config.num_ctx,
                 keep_alive: config.keep_alive, timeout: config.timeout, logger: logger)
    when "openai"
      OpenAICompatible.new(url: config.url, api_key: config.api_key, model: config.model,
                           timeout: config.timeout, reasoning_effort: config.reasoning_effort,
                           rewrite_reasoning_effort: config.rewrite_reasoning_effort,
                           prices: config.prices, logger: logger)
    end
  end
end
