require_relative "test_helper"
require "stringio"

class ConfigTest < Minitest::Test
  include TestHelpers

  # auth.origin is required: filled in unless the test gives auth.
  def config(values = nil, env: {}, logger: Logger.new(File::NULL), **keywords)
    Mio::Config.new(config_values(values || keywords), env: env, logger: logger)
  end

  def error(values, path)
    e = assert_raises(Mio::Config::Error) { config(values) }
    assert_includes e.message, path
    e
  end

  # The example is copied to mio.yml; its auth.origin is a placeholder to replace.
  def example(origin: nil)
    text = File.read(File.join(Mio::Config.root, "mio.example.yml"))
    text = text.sub(%r{https://<host>}, origin) if origin
    path = File.join(@tmp ||= Dir.mktmpdir, "mio.yml")
    File.write(path, text)
    Mio::Config.load(path, logger: Logger.new(File::NULL), env: {})
  end

  def teardown = (FileUtils.rm_rf(@tmp) if @tmp)

  def test_example_needs_its_origin_replaced
    e = assert_raises(Mio::Config::Error) { example }
    assert_includes e.message, "auth.origin"
    assert_equal "https://mio.example.net", example(origin: "https://mio.example.net").auth_origin
  end

  def test_example_loads_and_validates
    cfg = example(origin: "https://mio.example.net")
    assert_equal "local", cfg.llm.name
    assert_equal "together", cfg.llm(:together).name
    assert_equal "meta-models/Muse-Glimmer-30B", cfg.llm(:together).model
    assert_equal({ input: 0.35, cached_input: 0.04, output: 1.50 }, cfg.llm(:together).prices)
    assert_equal "https://example.com/billing", cfg.llm(:together).usage
    assert_nil cfg.llm(:local).usage
    assert_equal %w[local together], cfg.llms.map(&:name)
    assert_equal 7200, cfg.heartbeat_interval
    assert_equal 14, cfg.log_keep_days
  end

  def test_session_gap_minutes
    assert_equal 60, config.session_gap_minutes
    assert_equal 90, config(agent: { session_gap_minutes: 90 }).session_gap_minutes
    error({ agent: { session_gap_minutes: "90" } }, "agent.session_gap_minutes")
    error({ agent: { session_gap_minutes: 0 } }, "agent.session_gap_minutes")
  end

  def test_log_keep_days
    assert_equal 14, config.log_keep_days
    assert_equal 3, config(logs: { keep_days: 3 }).log_keep_days
    error({ logs: { keep_days: "3" } }, "logs.keep_days")
    error({ logs: { keep_days: 0 } }, "logs.keep_days")
    error({ logs: { keep: 3 } }, "logs.keep")
  end

  def test_auth_origin
    # Required: missing, empty or without an auth section, it stops.
    error({ auth: { origin: "" } }, "auth.origin")
    error({ auth: {} }, "auth.origin")
    e = assert_raises(Mio::Config::Error) { Mio::Config.new({}, env: {}) }
    assert_includes e.message, "auth.origin: is required"
    assert_equal "https://mio.example.net", config(auth: { origin: "https://Mio.example.net/" }).auth_origin
    assert_equal "https://mio.example:8443", config(auth: { origin: "https://mio.example:8443" }).auth_origin
    assert_equal "http://localhost:4567", config(auth: { origin: "http://localhost:4567" }).auth_origin
    ["http://mio.example.net", "https://100.64.0.1", "http://127.0.0.1:4567", "https://mio.example/path",
     "https://mio.example?x=1", "https://mio.example#x", "mio.example", "ftp://mio.example"].each do |bad|
      error({ auth: { origin: bad } }, "auth.origin")
    end
    error({ auth: { origin: 1 } }, "auth.origin")
    error({ auth: { orign: "https://x" } }, "auth.orign")
  end

  def test_defaults_match_the_old_environment_defaults
    cfg = config
    assert_equal ["local", "http://127.0.0.1:11434/v1", "muse-glimmer:30b-mlx", 900],
                 [cfg.llm.name, cfg.llm.url, cfg.llm.model, cfg.llm.timeout]
    remote = config(llms: { other: { url: "http://x", model: "m", data: "private" } }, agent: { llm: "other" })
    assert_equal 180, remote.llm.timeout
    assert_equal [6, 4000, 80], [cfg.max_tool_steps, cfg.history_tokens, cfg.reply_target_chars]
    refute cfg.search_given?
    assert_nil cfg.container_runtime
    assert_equal ["mio-fetcher", 3000, 60], [cfg.fetcher_image, cfg.fetch_max_chars, cfg.fetch_timeout]
    assert_equal [7200, "22:00-07:00", 30], [cfg.heartbeat_interval, cfg.heartbeat_quiet, cfg.heartbeat_idle_minutes]
    assert_equal File.join(Mio::Config.root, "data/mio.sqlite3"), cfg.db_path
    assert_equal File.join(Mio::Config.root, "persona.md"), cfg.persona_path
    assert_equal File.join(Mio::Config.root, "data/heartbeat.md"), cfg.heartbeat_path
    assert_equal "Asia/Tokyo", cfg.time_zone
  end

  def test_unknown_keys_at_each_level
    error({ typoo: true }, "typoo")
    error({ agent: { reply_char: 80 } }, "agent.reply_char")
    error({ llms: { local: { modle: "m" } } }, "llms.local.modle")
    error({ fetch: { max_char: 3000 } }, "fetch.max_char")
    error({ heartbeat: { intervall: 7200 } }, "heartbeat.intervall")
    error({ llms: { local: { url: "http://x", model: "m", prices: { cached: 0.04 } } } }, "llms.local.prices.cached")
  end

  def test_missing_or_unknown_endpoint
    error({ agent: { llm: "remote" } }, "agent.llm")
    error({ agent: { llm: "remote" } }, "remote")
  end

  # Every endpoint is OpenAI-compatible; there is nothing to choose.
  def test_api_num_ctx_and_keep_alive_are_unknown
    error({ llms: { local: { api: "openai", url: "http://x", model: "m", data: "private" } } }, "llms.local.api")
    error({ llms: { local: { num_ctx: 16_384, url: "http://x", model: "m", data: "private" } } }, "llms.local.num_ctx")
    error({ llms: { local: { keep_alive: "24h", url: "http://x", model: "m", data: "private" } } }, "llms.local.keep_alive")
  end

  # Web search is a toolset the family adds now; an old file still starts,
  # and the server says the section is not read (Mio.boot).
  def test_an_old_search_section_is_noticed_not_read
    cfg = example(origin: "https://mio.example.net")
    refute cfg.search_given?
    assert config(search: { api: "tavily", api_key_env: "TAVILY_API_KEY", max_results: 5 }).search_given?
  end

  def test_url_and_model_are_required
    error({ llms: { local: { model: "m" } } }, "llms.local.url")
    error({ llms: { local: { url: "http://x" } } }, "llms.local.model")
  end

  # llms.<name>.usage is opened by the app: http(s) URLs with a host only.
  def test_usage_link
    ok = ->(url) { config(llms: { local: { url: "http://x", model: "m", usage: url, data: "private" } }).llm.usage }
    assert_equal "https://billing.example/usage", ok.(" https://billing.example/usage ")
    assert_nil ok.("")
    assert_nil config.llm.usage
    ["javascript:alert(1)", "file:///etc/passwd", "billing.example", "https://a b", 1].each do |bad|
      error({ llms: { local: { url: "http://x", model: "m", usage: bad } } }, "llms.local.usage")
    end
  end

  # What an endpoint may be given is the family's to write; the inside's
  # chat sees the family's data, so its endpoint must say private.
  def test_llm_data
    assert_equal "private", config.llm.data # no llms: the endpoint on this machine
    local = { url: "http://x", model: "m" }
    cfg = config(llms: { local: local.merge(data: "private"), cloud: { url: "http://x", model: "m" } })
    assert_equal %w[private public], cfg.llms.map(&:data)
    e = error({ llms: { local: local } }, "agent.llm")
    assert_includes e.message, "llms.local.data: private"
    error({ llms: { local: local.merge(data: "public") } }, "agent.llm")
    error({ llms: { local: local.merge(data: "secret") } }, "llms.local.data")
  end

  def test_numbers_are_not_accepted_as_strings
    error({ agent: { max_tool_steps: "6" } }, "agent.max_tool_steps")
    error({ llms: { local: { url: "http://x", model: "m", timeout: "900" } } }, "llms.local.timeout")
    error({ llms: { local: { url: "http://x", model: "m", prices: { input: "0.35" } } } }, "llms.local.prices.input")
    error({ fetch: { timeout: [] } }, "fetch.timeout")
    error({ heartbeat: { interval: nil } }, "heartbeat.interval")
  end

  def test_api_keys_are_read_by_environment_variable_name
    cfg = config({ llms: { local: { url: "http://x", model: "m", api_key_env: "REMOTE_KEY", data: "private" } } },
                 env: { "REMOTE_KEY" => "secret", "TAVILY_API_KEY" => "tavily-secret" })
    assert_equal "secret", cfg.llm.api_key
    assert_nil config(llms: { local: { url: "http://x", model: "m", api_key_env: "UNSET", data: "private" } }).llm.api_key
  end

  def test_empty_api_key_only_warns
    io = StringIO.new
    config({ llms: { local: { url: "http://x", model: "m", api_key_env: "UNSET_KEY", data: "private" } } }, logger: Logger.new(io))
    assert_includes io.string, "UNSET_KEY is not set"
  end

  def test_legacy_variables_warn_and_are_ignored
    io = StringIO.new
    cfg = config({}, env: { "MIO_MODEL" => "obsolete-model", "MIO_LLM_URL" => "http://obsolete" }, logger: Logger.new(io))
    assert_includes io.string, "MIO_MODEL"
    assert_includes io.string, "ignored"
    assert_equal "muse-glimmer:30b-mlx", cfg.llm.model
  end

  def test_load_uses_only_the_selected_file_and_mio_config_can_select_it
    Dir.mktmpdir do |dir|
      path = File.join(dir, "custom.yml")
      auth = "auth:\n  origin: #{ORIGIN}\n"
      File.write(path, "#{auth}agent:\n  reply_chars: 123\n")
      cfg = Mio::Config.load(path, logger: Logger.new(File::NULL), env: {})
      assert_equal 123, cfg.reply_target_chars
      File.write(path, "#{auth}agent:\n  reply_chars: 456\n")
      assert_equal 123, cfg.reply_target_chars # loaded once
      assert_equal 456, Mio::Config.load(logger: Logger.new(File::NULL), env: { "MIO_CONFIG" => path }).reply_target_chars
    end
  end

  # auth.origin has no default, so the file is required.
  def test_missing_file_stops
    Dir.mktmpdir do |dir|
      e = assert_raises(Mio::Config::Error) { Mio::Config.load(File.join(dir, "missing.yml"), logger: Logger.new(File::NULL), env: {}) }
      assert_includes e.message, "missing.yml: not found"
      assert_includes e.message, "auth.origin"
    end
  end

  # Only auth.origin is needed; everything else has defaults.
  def test_file_with_only_the_origin_uses_defaults
    Dir.mktmpdir do |dir|
      path = File.join(dir, "mio.yml")
      File.write(path, "auth:\n  origin: #{ORIGIN}\n")
      cfg = Mio::Config.load(path, logger: Logger.new(File::NULL), env: {})
      assert_equal 80, cfg.reply_target_chars
      assert_equal ORIGIN, cfg.auth_origin
    end
  end

  def test_relative_paths_are_relative_to_the_project_root
    cfg = config(db: "tmp/db.sqlite3", persona: "tmp/persona.md", heartbeat: { path: "tmp/heartbeat.md" })
    [cfg.db_path, cfg.persona_path, cfg.heartbeat_path].each do |path|
      assert_equal Mio::Config.root, File.dirname(File.dirname(path))
    end
  end
end
