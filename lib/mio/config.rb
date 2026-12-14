require "yaml"
require "logger"
require "uri"

module Mio
  # Settings are read once, from mio.yml; only API keys stay in the
  # environment. Relative paths are relative to the project root.
  class Config
    class Error < StandardError; end

    ROOT = File.expand_path("../..", __dir__)
    LEGACY_ENV = %w[
      MIO_LLM_API MIO_LLM_URL MIO_LLM_MODEL MIO_LLM_TIMEOUT MIO_LLM_REASONING_EFFORT
      MIO_LLM_REWRITE_REASONING_EFFORT MIO_LLM_PRICE_INPUT MIO_LLM_PRICE_CACHED_INPUT MIO_LLM_PRICE_OUTPUT MIO_LLM_API_KEY
      OLLAMA_URL MIO_MODEL MIO_NUM_CTX MIO_KEEP_ALIVE MIO_OLLAMA_TIMEOUT
      MIO_CONTAINER_RUNTIME MIO_FETCHER_IMAGE MIO_FETCH_MAX_CHARS MIO_FETCH_TIMEOUT
      MIO_SEARCH_MAX_RESULTS MIO_SEARCH_SNIPPET_CHARS MIO_MAX_TOOL_STEPS MIO_HISTORY_TOKENS
      MIO_REPLY_CHARS MIO_HEARTBEAT_INTERVAL MIO_HEARTBEAT_QUIET MIO_HEARTBEAT_IDLE_MINUTES
      MIO_HEARTBEAT MIO_DB MIO_PERSONA TZ
    ].freeze

    # One named inference endpoint. api_key_env names an environment variable;
    # the key itself never appears in the YAML file. usage: an http(s) URL of
    # the service's own usage / billing page, only shown as a link in the app.
    # data: what it may be given, written by the family (an endpoint sees
    # the whole context, and nothing but this file can tell where it goes):
    # private (the family's data too) or public (only what may go outside;
    # the default).
    class LLM
      DATA = %w[private public].freeze

      attr_reader :name, :api, :url, :model, :num_ctx, :keep_alive, :timeout,
                  :reasoning_effort, :rewrite_reasoning_effort, :prices, :api_key_env, :usage, :data

      def initialize(name, values, env: ENV)
        @name = name
        @api = values["api"]
        @url = values["url"]
        @model = values["model"]
        @num_ctx = values["num_ctx"]
        @keep_alive = values["keep_alive"]
        @timeout = values["timeout"]
        @reasoning_effort = values["reasoning_effort"]
        @rewrite_reasoning_effort = values["rewrite_reasoning_effort"]
        @prices = values["prices"]&.transform_keys(&:to_sym) if values["prices"]
        @prices = nil unless @prices&.size == 3
        @api_key_env = values["api_key_env"]
        @usage = values["usage"]
        @data = values["data"] || "public"
        @env = env
      end

      def api_key = api_key_env ? @env[api_key_env] : nil

      def private? = data == "private"
    end

    def self.root = ROOT

    # The file is required: auth.origin has no default.
    def self.load(path = nil, logger: Logger.new($stdout), env: ENV)
      path ||= env["MIO_CONFIG"] || File.join(ROOT, "mio.yml")
      raise Error, "#{path}: not found; copy mio.example.yml to mio.yml and set auth.origin" unless File.exist?(path)

      begin
        data = YAML.safe_load_file(path, permitted_classes: [], aliases: false) || {}
      rescue Psych::Exception => e
        raise Error, "#{path}: #{e.message}"
      end
      new(data, logger: logger, env: env)
    rescue Errno::ENOENT, Errno::EACCES => e
      raise Error, "#{path}: #{e.message}"
    end

    def initialize(values = {}, logger: nil, env: ENV)
      values = normalize_map(values, "")
      reject_unknown(values, %w[llms agent research documents mindsets toolsets credentials search fetch heartbeat logs auth db persona time_zone], "")
      # Without llms: the Ollama on this machine, which may see everything.
      llms = normalize_map(values.fetch("llms", { "local" => { "data" => "private" } }), "llms")
      raise Error, "llms: at least one inference endpoint is required" if llms.empty?

      @llms = llms.to_h do |name, settings|
        prefix = "llms.#{name}"
        settings = normalize_map(settings, prefix)
        reject_unknown(settings, %w[api url model api_key_env timeout num_ctx keep_alive reasoning_effort
                                    rewrite_reasoning_effort prices usage data], prefix)
        api = string(settings, "api", "#{prefix}.api", default: "ollama")
        raise Error, "#{prefix}.api: must be ollama or openai, got #{api.inspect}" unless %w[ollama openai].include?(api)

        defaults = if api == "ollama"
                     { "url" => "http://127.0.0.1:11434", "model" => "muse-glimmer:30b-mlx",
                       "timeout" => 900, "num_ctx" => 16_384, "keep_alive" => "24h" }
                   else
                     { "timeout" => 180, "num_ctx" => 16_384, "keep_alive" => "24h" }
                   end
        settings = defaults.merge(settings).merge("api" => api)
        %w[url model].each do |key|
          value = string(settings, key, "#{prefix}.#{key}")
          raise Error, "#{prefix}.#{key}: is required" if value.to_s.empty?
        end
        numbers(settings, prefix, { "timeout" => :integer, "num_ctx" => :integer })
        if (prices = settings["prices"])
          prices = normalize_map(prices, "#{prefix}.prices")
          reject_unknown(prices, %w[input cached_input output], "#{prefix}.prices")
          numbers(prices, "#{prefix}.prices", { "input" => :float, "cached_input" => :float, "output" => :float })
        end
        settings["api_key_env"] = string(settings, "api_key_env", "#{prefix}.api_key_env")
        settings["keep_alive"] = string(settings, "keep_alive", "#{prefix}.keep_alive")
        settings["usage"] = web_url(settings, "usage", "#{prefix}.usage")
        data = string(settings, "data", "#{prefix}.data")
        unless data.nil? || LLM::DATA.include?(data)
          raise Error, "#{prefix}.data: must be private or public, got #{data.inspect}"
        end
        unless name.is_a?(String) || name.is_a?(Symbol)
          raise Error, "llms: endpoint names must be strings, got #{name.inspect}"
        end
        [name.to_s, LLM.new(name.to_s, settings, env: env)]
      end

      agent = section(values, "agent", { "llm" => "local", "max_tool_steps" => 6, "history_tokens" => 4000, "reply_chars" => 80,
                                         "session_gap_minutes" => 60 })
      @agent_llm = string(agent, "llm", "agent.llm")
      raise Error, "agent.llm: unknown inference endpoint #{@agent_llm.inspect}" unless @llms.key?(@agent_llm)
      # The inside's chat sees the family's data (Mindsets: its mindsets touch it).
      unless @llms[@agent_llm].private?
        raise Error, "agent.llm: #{@agent_llm} is given the family's data; set llms.#{@agent_llm}.data: private " \
                     "(only on an endpoint you trust with it)"
      end
      numbers(agent, "agent", { "max_tool_steps" => :integer, "history_tokens" => :integer, "reply_chars" => :integer,
                                "session_gap_minutes" => :integer })
      raise Error, "agent.session_gap_minutes: must be at least 1" if agent["session_gap_minutes"] < 1
      @agent = agent

      # The outside (research): its own endpoint, chosen by name. Which one is
      # the family's call; any endpoint in llms will do.
      old = values["research"].is_a?(Hash) ? values["research"].transform_keys(&:to_s) : {}
      if old.key?("result_chars")
        raise Error, "research.result_chars: replaced by research.report_chars (the length of a research note, default 3000)"
      end
      if old.key?("reports_dir")
        raise Error, "research.reports_dir: replaced by documents.dir (default data/documents; results go to its unchecked/)"
      end
      @research = section(values, "research", { "llm" => @agent_llm, "max_tool_steps" => 10, "report_chars" => 3000,
                                               "private_terms" => "data/private_terms.txt" })
      @research_llm = string(@research, "llm", "research.llm")
      raise Error, "research.llm: unknown inference endpoint #{@research_llm.inspect}" unless @llms.key?(@research_llm)
      numbers(@research, "research", { "max_tool_steps" => :integer, "report_chars" => :integer })
      raise Error, "research.report_chars: must be at least 500" if @research["report_chars"] < 500
      @research["private_terms"] = string(@research, "private_terms", "research.private_terms") || ""

      @documents = section(values, "documents", { "dir" => "data/documents" })
      @documents["dir"] = string(@documents, "dir", "documents.dir").to_s
      raise Error, "documents.dir: is required" if @documents["dir"].empty?

      @mindsets = section(values, "mindsets", { "dir" => "data/mindsets" })
      @mindsets["dir"] = string(@mindsets, "dir", "mindsets.dir").to_s
      raise Error, "mindsets.dir: is required" if @mindsets["dir"].empty?

      @toolsets = section(values, "toolsets", { "dir" => "data/toolsets" })
      @toolsets["dir"] = string(@toolsets, "dir", "toolsets.dir").to_s
      raise Error, "toolsets.dir: is required" if @toolsets["dir"].empty?

      @credentials = section(values, "credentials", { "key_file" => "data/credentials.key" })
      @credentials["key_file"] = string(@credentials, "key_file", "credentials.key_file").to_s
      raise Error, "credentials.key_file: is required" if @credentials["key_file"].empty?

      @search = section(values, "search", { "api" => "tavily", "api_key_env" => "TAVILY_API_KEY", "max_results" => 5,
                                          "snippet_chars" => 300 })
      search_api = string(@search, "api", "search.api")
      raise Error, "search.api: must be tavily, got #{search_api.inspect}" unless %w[tavily].include?(search_api)
      @search["api_key_env"] = string(@search, "api_key_env", "search.api_key_env") || ""
      numbers(@search, "search", { "max_results" => :integer, "snippet_chars" => :integer })

      @fetch = section(values, "fetch", { "runtime" => nil, "image" => "mio-fetcher", "max_chars" => 3000, "timeout" => 60 })
      string(@fetch, "image", "fetch.image")
      numbers(@fetch, "fetch", { "max_chars" => :integer, "timeout" => :integer })
      runtime = string(@fetch, "runtime", "fetch.runtime")
      unless runtime.nil? || %w[docker podman].include?(runtime)
        raise Error, "fetch.runtime: must be docker or podman, got #{runtime.inspect}"
      end

      @heartbeat = section(values, "heartbeat", { "interval" => 7200, "quiet" => "22:00-07:00", "idle_minutes" => 30,
                                                "path" => "data/heartbeat.md" })
      @heartbeat["quiet"] = string(@heartbeat, "quiet", "heartbeat.quiet") || ""
      @heartbeat["path"] = string(@heartbeat, "path", "heartbeat.path") || ""
      numbers(@heartbeat, "heartbeat", { "interval" => :integer, "idle_minutes" => :integer })

      @logs = section(values, "logs", { "keep_days" => 14 })
      numbers(@logs, "logs", { "keep_days" => :integer })
      raise Error, "logs.keep_days: must be at least 1" if @logs["keep_days"] < 1

      # Passkey sign-in (see Auth): required, every /api/ call needs a
      # signed-in family member. The relying party ID is its host, so
      # passkeys stop working if it changes.
      @auth = section(values, "auth", { "origin" => nil })
      @auth["origin"] = parse_auth_origin(string(@auth, "origin", "auth.origin"))

      @db_path = project_path(string(values, "db", "db", default: "data/mio.sqlite3"))
      @persona_path = project_path(string(values, "persona", "persona", default: "persona.md"))
      @time_zone = string(values, "time_zone", "time_zone", default: "Asia/Tokyo")
      @env = env
      warn_legacy_env(logger, env)
      [@search["api_key_env"], *@llms.values.map(&:api_key_env)].compact.uniq.each do |name|
        logger&.warn("#{name} is not set (api_key_env); the service will not work") if env[name].to_s.empty?
      end
    end

    def llm(name = @agent_llm)
      @llms.fetch(name.to_s) { raise ArgumentError, "unknown inference endpoint #{name.inspect}" }
    end

    # Every endpoint, in the file's order.
    def llms = @llms.values
    def agent_llm = @agent_llm
    def research_llm = @research_llm
    def research_max_tool_steps = @research["max_tool_steps"]
    def research_report_chars = @research["report_chars"]
    # Documents, one Markdown file each, in unchecked/ checked/ quarantine/;
    # the original, edited by hand freely.
    def documents_dir = project_path(@documents["dir"])
    # Defined Mindsets, in proposed/ and active/ (Mindsets::Store).
    def mindsets_dir = project_path(@mindsets["dir"])
    # The family's HTTP toolsets, in proposed/ and active/ (HTTPToolset::Store).
    def toolsets_dir = project_path(@toolsets["dir"])
    # The key credentials are encrypted with, unless MIO_CREDENTIALS_KEY is set (Credentials).
    def credentials_key_path = project_path(@credentials["key_file"])
    # Where research notes were before documents (moved once at startup).
    def old_reports_dir = project_path("data/reports")
    # Words that must never leave the house (Privacy::Rules).
    def private_terms_path = project_path(@research["private_terms"])
    def search_api = @search["api"]
    def search_api_key = @env[@search["api_key_env"]]
    def search_max_results = @search["max_results"]
    def search_snippet_chars = @search["snippet_chars"]
    def container_runtime = @fetch["runtime"]
    def fetcher_image = @fetch["image"]
    def fetch_max_chars = @fetch["max_chars"]
    def fetch_timeout = @fetch["timeout"]
    def max_tool_steps = @agent["max_tool_steps"]
    def history_tokens = @agent["history_tokens"]
    def reply_target_chars = @agent["reply_chars"]
    # Minutes of silence after which a family message starts a new chat session (Sessions).
    def session_gap_minutes = @agent["session_gap_minutes"]
    def heartbeat_interval = @heartbeat["interval"]
    def heartbeat_quiet = @heartbeat["quiet"]
    def heartbeat_idle_minutes = @heartbeat["idle_minutes"]
    def heartbeat_path = project_path(@heartbeat["path"])
    # Days the log lines kept in the DB (see Logs) are kept.
    def log_keep_days = @logs["keep_days"]
    # Where the sign-in page is served (the server URL the app uses). Always set.
    def auth_origin = @auth["origin"]
    attr_reader :db_path, :persona_path, :time_zone

    private

    def normalize_map(value, path)
      raise Error, "#{path}: must be a mapping" unless value.is_a?(Hash)
      unless value.keys.all? { _1.is_a?(String) || _1.is_a?(Symbol) }
        raise Error, "#{path}: keys must be strings"
      end
      value.to_h { [_1.to_s, _2] }
    end

    def section(values, name, defaults)
      section = normalize_map(values.fetch(name, {}), name)
      reject_unknown(section, defaults.keys, name)
      defaults.merge(section)
    end

    def reject_unknown(values, allowed, prefix)
      values.each_key do |key|
        next if allowed.include?(key)
        raise Error, "#{[prefix, key].reject(&:empty?).join(".")}: unknown key"
      end
    end

    def numbers(values, prefix, names)
      names.each do |name, type|
        next unless values.key?(name)
        value = values[name]
        valid = type == :integer ? value.is_a?(Integer) : value.is_a?(Numeric) && !value.is_a?(Complex)
        raise Error, "#{[prefix, name].reject(&:empty?).join(".")}: must be a number, got #{value.inspect}" unless valid
      end
    end

    def string(values, key, path, default: nil)
      value = values.fetch(key, default)
      raise Error, "#{path}: must be a string" unless value.nil? || value.is_a?(String)
      value
    end

    def project_path(path) = File.expand_path(path, ROOT)

    # An http(s) URL with a host, or nil when empty: the app opens it, so
    # nothing else (javascript:, file:) is accepted.
    def web_url(values, key, path)
      value = string(values, key, path)
      return nil if value.to_s.strip.empty?
      uri = URI.parse(value.strip)
      raise Error, "#{path}: must be an http(s) URL, got #{value.inspect}" unless %w[http https].include?(uri.scheme&.downcase) && uri.host
      value.strip
    rescue URI::InvalidURIError
      raise Error, "#{path}: must be an http(s) URL, got #{value.inspect}"
    end

    # https://host[:port], or http://localhost[:port] for trying it out on
    # this Mac (WebAuthn allows no other plain http, and no IP addresses).
    # Normalized to scheme://host[:port], as browsers send Origin. Required.
    def parse_auth_origin(value)
      if value.nil? || value.strip.empty?
        raise Error, "auth.origin: is required; set it to the server URL the app uses " \
                     "(https://<host>, or http://localhost:4567 to try it on this Mac)"
      end
      uri = URI.parse(value.strip) rescue nil
      ok = uri && uri.host && !uri.host.empty? && [nil, "", "/"].include?(uri.path) && uri.query.nil? && uri.fragment.nil? && uri.userinfo.nil? &&
           (uri.scheme == "https" || (uri.scheme == "http" && uri.host == "localhost")) &&
           !uri.host.match?(/\A[\d.]+\z|:/)
      raise Error, "auth.origin: must be https://<host> (or http://localhost:<port>), got #{value.inspect}" unless ok
      default_port = uri.scheme == "https" ? 443 : 80
      "#{uri.scheme}://#{uri.host.downcase}#{uri.port == default_port ? "" : ":#{uri.port}"}"
    end


    def warn_legacy_env(logger, env)
      legacy = LEGACY_ENV.select { env.key?(_1) }
      logger&.warn("old settings environment variables are ignored; move them to mio.yml: #{legacy.join(", ")}") if legacy.any?
    end
  end
end
