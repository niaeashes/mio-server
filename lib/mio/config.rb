require "yaml"
require "logger"
require "uri"

module Mio
  # Settings are read once, from mio.yml; only API keys stay in the
  # environment. Relative paths are relative to the project root.
  class Config
    class Error < StandardError; end

    ROOT = File.expand_path("../..", __dir__)

    # One named inference endpoint. api_key_env names an environment variable;
    # the key itself never appears in the YAML file. usage: an http(s) URL of
    # the service's own usage / billing page, only shown as a link in the app.
    # data: what it may be given, written by the family (an endpoint sees
    # the whole context, and nothing but this file can tell where it goes):
    # private (the family's data too) or public (only what may go outside;
    # the default).
    class LLM
      DATA = %w[private public].freeze

      attr_reader :name, :url, :model, :timeout,
                  :reasoning_effort, :rewrite_reasoning_effort, :prices, :api_key_env, :usage, :data

      def initialize(name, values, env: ENV)
        @name = name
        @url = values["url"]
        @model = values["model"]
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
      @logger = logger
      values = normalize_map(values, "")
      values = drop_unknown(values, %w[llms agent research workers documents mindsets toolsets credentials fetch logs auth db persona time_zone], "")
      # Without llms: an OpenAI-compatible API on this machine, which may see everything.
      llms = normalize_map(values.fetch("llms", { "local" => { "url" => "http://127.0.0.1:11434/v1", "model" => "muse-glimmer:30b-mlx",
                                                                "timeout" => 900, "data" => "private" } }), "llms")
      raise Error, "llms: at least one inference endpoint is required" if llms.empty?

      @llms = llms.to_h do |name, settings|
        prefix = "llms.#{name}"
        settings = normalize_map(settings, prefix)
        settings = drop_unknown(settings, %w[url model api_key_env timeout reasoning_effort rewrite_reasoning_effort prices usage data],
                                prefix)
        settings = { "timeout" => 180 }.merge(settings)
        %w[url model].each do |key|
          value = string(settings, key, "#{prefix}.#{key}")
          raise Error, "#{prefix}.#{key}: is required" if value.to_s.empty?
        end
        numbers(settings, prefix, { "timeout" => :integer })
        if (prices = settings["prices"])
          prices = normalize_map(prices, "#{prefix}.prices")
          prices = drop_unknown(prices, %w[input cached_input output], "#{prefix}.prices")
          settings["prices"] = prices
          numbers(prices, "#{prefix}.prices", { "input" => :float, "cached_input" => :float, "output" => :float })
        end
        settings["api_key_env"] = string(settings, "api_key_env", "#{prefix}.api_key_env")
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
      @research = section(values, "research", { "llm" => @agent_llm, "max_tool_steps" => 10, "report_chars" => 3000,
                                               "private_terms" => "data/private_terms.txt" })
      @research_llm = string(@research, "llm", "research.llm")
      raise Error, "research.llm: unknown inference endpoint #{@research_llm.inspect}" unless @llms.key?(@research_llm)
      numbers(@research, "research", { "max_tool_steps" => :integer, "report_chars" => :integer })
      raise Error, "research.report_chars: must be at least 500" if @research["report_chars"] < 500
      @research["private_terms"] = string(@research, "private_terms", "research.private_terms") || ""

      @workers = parse_workers(values.fetch("workers", [{ "takes" => DB::PRIORITIES }]))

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

      @fetch = section(values, "fetch", { "runtime" => nil, "image" => "mio-fetcher", "max_chars" => 3000, "timeout" => 60 })
      string(@fetch, "image", "fetch.image")
      numbers(@fetch, "fetch", { "max_chars" => :integer, "timeout" => :integer })
      runtime = string(@fetch, "runtime", "fetch.runtime")
      unless runtime.nil? || %w[docker podman].include?(runtime)
        raise Error, "fetch.runtime: must be docker or podman, got #{runtime.inspect}"
      end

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
      @llms.values.map(&:api_key_env).compact.uniq.each do |name|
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
    # The workers to run (Worker): for each, the job priorities it takes,
    # the highest first.
    def workers = @workers
    # Documents, one Markdown file each, in unchecked/ checked/ quarantine/;
    # the original, edited by hand freely.
    def documents_dir = project_path(@documents["dir"])
    # Defined Mindsets, in proposed/ and active/ (Mindsets::Store).
    def mindsets_dir = project_path(@mindsets["dir"])
    # The family's HTTP toolsets, in proposed/ and active/ (HTTPToolset::Store).
    def toolsets_dir = project_path(@toolsets["dir"])
    # The key credentials are encrypted with, unless MIO_CREDENTIALS_KEY is set (Credentials).
    def credentials_key_path = project_path(@credentials["key_file"])
    # Words that must never leave the house (Privacy::Rules).
    def private_terms_path = project_path(@research["private_terms"])
    def container_runtime = @fetch["runtime"]
    def fetcher_image = @fetch["image"]
    def fetch_max_chars = @fetch["max_chars"]
    def fetch_timeout = @fetch["timeout"]
    def max_tool_steps = @agent["max_tool_steps"]
    def history_tokens = @agent["history_tokens"]
    def reply_target_chars = @agent["reply_chars"]
    # Minutes of silence after which a family message starts a new chat session (Sessions).
    def session_gap_minutes = @agent["session_gap_minutes"]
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
      defaults.merge(drop_unknown(section, defaults.keys, name))
    end

    # Unknown keys (typos, settings from before) are only warned about and left out.
    def drop_unknown(values, allowed, prefix)
      values.reject do |key, _|
        next false if allowed.include?(key)
        @logger&.warn("#{[prefix, key].reject(&:empty?).join(".")}: unknown key, ignored")
        true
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

    # workers: a list of {takes: [high / middle / low ...]}. One must take
    # high: the family's chat runs nowhere else.
    def parse_workers(list)
      raise Error, "workers: must be a list of workers ({takes: [...]})" unless list.is_a?(Array) && !list.empty?
      workers = list.each_with_index.map do |w, i|
        prefix = "workers[#{i}]"
        w = drop_unknown(normalize_map(w, prefix), %w[takes], prefix)
        takes = w["takes"]
        unless takes.is_a?(Array) && !takes.empty? && takes.all? { DB::PRIORITIES.include?(_1) }
          raise Error, "#{prefix}.takes: must be a list of #{DB::PRIORITIES.join(" / ")}, got #{takes.inspect}"
        end
        DB::PRIORITIES & takes
      end
      raise Error, "workers: at least one worker must take high (the family's chat)" unless workers.any? { _1.include?("high") }
      @logger&.warn("workers: none takes middle; tasks will not run") unless workers.any? { _1.include?("middle") }
      workers
    end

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
  end
end
