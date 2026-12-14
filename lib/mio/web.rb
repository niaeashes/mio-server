require "net/http"
require "json"
require "open3"
require "securerandom"
require_relative "credentials"

module Mio
  # The two ways out to the Web. Only the outside (Research) holds them.

  # Tavily search. The API key lives only in this process: the credential
  # "tavily" when the family has set it (Credentials), else the old
  # environment variable (search.api_key_env).
  class TavilySearch
    ENDPOINT = URI("https://api.tavily.com/search")
    CREDENTIAL = Credentials::Slot.new(name: "tavily", toolset: "web", purpose: "Web search (Tavily API key)",
                                       origin: "https://api.tavily.com")

    # credentials: a Credentials::Store.
    def initialize(api_key:, max_results:, snippet_chars:, credentials: nil)
      @api_key = api_key
      @credentials = credentials
      @max_results = max_results
      @snippet_chars = snippet_chars
    end

    def search(query)
      body = { query: query, max_results: @max_results, search_depth: "basic" }
      code, text = if @credentials&.usable?(CREDENTIAL.name)
                     Credentials::HTTP.new(@credentials, toolset: CREDENTIAL.toolset)
                                      .post_json(ENDPOINT.to_s, body, credential: CREDENTIAL.name, tool: "web_search")
                   else
                     with_env_key(body)
                   end
      raise "tavily #{code}" unless (200..299).cover?(code)
      JSON.parse(text).fetch("results", []).map do |r|
        { title: r["title"].to_s, url: r["url"].to_s, content: Fetcher.truncate(r["content"].to_s.gsub(/\s+/, " "), @snippet_chars) }
      end
    end

    private

    def with_env_key(body)
      raise "the tavily credential is not set (ask for it in the chat)" if @api_key.to_s.empty?
      req = Net::HTTP::Post.new(ENDPOINT, "Content-Type" => "application/json", "Authorization" => "Bearer #{@api_key}")
      req.body = JSON.generate(body)
      res = Net::HTTP.start(ENDPOINT.host, ENDPOINT.port, use_ssl: true, open_timeout: 15, read_timeout: 60) { _1.request(req) }
      [res.code.to_i, res.body.to_s]
    end
  end

  # Runs fetcher/ (Python + trafilatura) in a throwaway container. No env vars
  # or volumes are passed in, so the container never sees the Tavily key.
  class Fetcher
    def self.truncate(text, max)
      text.length > max ? "#{text[0, max]}\n…(rest omitted)" : text
    end

    def initialize(runtime:, image:, max_chars:, timeout:, logger: nil)
      @runtime = runtime || detect_runtime
      @image = image
      @max_chars = max_chars
      @timeout = timeout
      @logger = logger
    end

    def fetch(url)
      name = "mio-fetch-#{SecureRandom.hex(4)}"
      cmd = [
        @runtime, "run", "--rm", "--name", name,
        "--read-only", "--tmpfs", "/tmp", "--cap-drop", "ALL",
        "--security-opt", "no-new-privileges", "--memory", "512m", "--pids-limit", "128",
        @image, url, (@max_chars * 2).to_s,
      ]
      out, err, status = run_with_timeout(cmd, name)
      raise "fetcher exited #{status.exitstatus}: #{err.to_s.lines.last(3).join.strip}" unless status.success?
      data = JSON.parse(out)
      raise data["error"].to_s if data["error"]
      { title: data["title"].to_s, text: self.class.truncate(data["text"].to_s, @max_chars) }
    end

    private

    def run_with_timeout(cmd, name)
      Open3.popen3(*cmd) do |stdin, stdout, stderr, wait|
        stdin.close
        out_t = Thread.new { stdout.read }
        err_t = Thread.new { stderr.read }
        unless wait.join(@timeout)
          system(@runtime, "rm", "-f", name, out: File::NULL, err: File::NULL)
          Process.kill("KILL", wait.pid) rescue nil
          raise "timeout after #{@timeout}s"
        end
        [out_t.value, err_t.value, wait.value]
      end
    end

    def detect_runtime
      %w[docker podman].find { |c| system("which", c, out: File::NULL, err: File::NULL) } || "docker"
    end
  end
end
