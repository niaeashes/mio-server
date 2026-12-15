require "json"
require "rack"

module Mio
  # HTTP side: JSON API + SSE for the apps.
  # Listens on 127.0.0.1 by default; an https reverse proxy forwards to it.
  # Who is speaking: the user of the bearer token (Auth; sign-in is
  # required), and every /api/ call but the token exchange needs one; the
  # sign-in page is under /auth/.
  # GET /api/version needs no sign-in: the app asks it first, so it can say
  # which side to update before anything else (it tells only these numbers).
  class App
    # The API level, for apps released separately from the server.
    # API_VERSION goes up by one when the API gains something an app may
    # rely on; fields, events and paths stay as they are once released, so
    # older apps keep working. MIN_APP_API goes up only when that cannot be
    # kept: apps below it are told to update.
    # 2: /api/mindsets; 3: /api/credentials, credential_request / credential_note messages; 4: /api/toolsets;
    # 5: tasks carry due_at / repeat / tell, kind todo, status scheduled / cancelled; /api/status has no reminders
    # (they are tasks); jobs carry mindset (the Mindset each went to) and answer_as (reply / verdict / document);
    # kind stays, as it was
    API_VERSION = 5
    MIN_APP_API = 1

    MAX_MESSAGE_CHARS = 4000

    TASKS = 100
    JOBS = 30
    TASK_KEYS = %w[id scope kind status requested_by origin blocked_reason error document mindset created_at finished_at due_at repeat
                   tell].freeze
    JOB_KEYS = %w[id mindset answer_as status error created_at started_at finished_at session inferences input_tokens output_tokens
                  generation_ms].freeze
    LOGS = 200
    MAX_LOGS = 1000
    LOG_KEYS = %w[id at level job_id session text].freeze
    AUTH_FILES = {
      "/auth/login" => ["login.html", "text/html; charset=utf-8"],
      "/auth/login.js" => ["login.js", "text/javascript; charset=utf-8"],
      "/auth/login.css" => ["login.css", "text/css; charset=utf-8"],
    }.freeze
    # The sign-in page loads its own script and style and talks to this server only.
    AUTH_PAGE_HEADERS = {
      "content-security-policy" => "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; " \
                                   "form-action 'none'; frame-ancestors 'none'; base-uri 'none'",
      "cache-control" => "no-store",
      "x-content-type-options" => "nosniff",
      "referrer-policy" => "no-referrer",
    }.freeze

    # heartbeat_items: a Heartbeat::Items (for /api/status).
    # sessions: a Sessions (for /api/logs). clock: now, for the usage's month.
    # usage_links: [{"llm", "url"}], each endpoint's own usage page
    # (llms.<name>.usage, checked to be http(s) by Config).
    # auth: an Auth (required). mindsets: a Mindsets::Store. credentials: a
    # Credentials::Store. toolsets: an HTTPToolset::Store.
    def initialize(db:, hub:, worker:, persona:, auth:, documents: nil, heartbeat_items: nil, sessions: nil,
                   clock: -> { Time.now }, usage_links: [], logger: nil, mindsets: nil, credentials: nil, toolsets: nil)
      @db = db
      @toolsets = toolsets
      @mindsets = mindsets
      @credentials = credentials
      @clock = clock
      @usage_links = usage_links
      @auth = auth
      @logger = logger
      @sessions = sessions || Sessions.new(db: db)
      @hub = hub
      @worker = worker
      @persona = persona
      @documents = documents
      @heartbeat_items = heartbeat_items
    end

    def call(env)
      req = Rack::Request.new(env)
      return auth_route(req) if req.path_info.start_with?("/auth/")
      return exchange_token(req) if [req.request_method, req.path_info] == ["POST", "/api/auth/token"]
      return no_store(json(api: API_VERSION, min_app_api: MIN_APP_API)) if [req.request_method, req.path_info] == ["GET", "/api/version"]

      me = me(env)
      return json({ error: "unauthorized", sign_in: "/auth/login" }, 401) if me.nil? && req.path_info.start_with?("/api/")

      case [req.request_method, req.path_info]
      in ["GET", "/api/session"]
        # auth is kept for apps that read it.
        json(me: me, persona: { name: @persona.name, avatar: @persona.avatar }, auth: "passkey")
      in ["DELETE", "/api/auth/token"]
        @auth.sign_out(Auth.bearer(env))
        @logger&.info("signed out: user #{me[:user_id]}")
        [204, {}, []]
      # The signed-in user's devices; another of them can be signed out.
      in ["GET", "/api/auth/devices"]
        no_store(json(devices: @auth.devices(me[:user_id], current_token: Auth.bearer(env))))
      in ["DELETE", %r{\A/api/auth/devices/(\d+)\z}]
        id = req.path_info[%r{(\d+)\z}, 1].to_i
        if @auth.sign_out_device(me[:user_id], id)
          @logger&.info("signed out device #{id}: user #{me[:user_id]}")
          [204, {}, []]
        else
          json({ error: "not found" }, 404)
        end
      in ["POST", "/api/invites"]
        invite = @auth.invite(created_by: me[:user_id])
        @logger&.info("invite made by user #{me[:user_id]}, until #{invite["expires_at"]}")
        no_store(json(invite, 201))
      in ["GET", "/api/messages"] then json(messages: @db.messages(after: req.params["after"]&.to_i))
      in ["POST", "/api/messages"] then post_message(req, me)
      in ["GET", "/api/events"] then events
      in ["GET", "/api/tasks"] then tasks_json
      in ["GET", "/api/status"] then json(status_json)
      in ["GET", "/api/logs"] then json(logs_json(req.params))
      # Documents: read from the files every time (hand edits show at once).
      # Documents and logs carry text from the Web: clients must not render
      # HTML or arbitrary Markdown, only headings, paragraphs, lists, links,
      # emphasis and code, with http(s) links only.
      in ["GET", "/api/documents"] then json(documents: @documents ? @documents.list : [])
      in ["GET", %r{\A/api/documents/([a-z]+)/([^/]+)\z}]
        # Documents#read accepts known states and plain names only, and
        # stays in the state's directory.
        state, name = req.path_info.match(%r{\A/api/documents/([a-z]+)/([^/]+)\z}).captures
        doc = @documents&.read(state, Rack::Utils.unescape_path(name))
        doc ? json(document: doc) : json({ error: "not found" }, 404)
      # Mindsets: Mio proposes, a signed-in family member approves (moves it
      # to active/), declines or retires it. Each carries what follows from
      # its toolsets (side, traits) or why it cannot be used (error).
      in ["GET", "/api/mindsets"] then json(mindsets: @mindsets ? @mindsets.list : [])
      in ["GET", %r{\A/api/mindsets/([a-z]+)/([^/]+)\z}]
        state, name = req.path_info.match(%r{\A/api/mindsets/([a-z]+)/([^/]+)\z}).captures
        m = @mindsets&.read(state, name)
        m ? json(mindset: m) : json({ error: "not found" }, 404)
      in ["POST", %r{\A/api/mindsets/proposed/([^/]+)/approve\z}]
        approve_mindset(req.path_info[%r{\A/api/mindsets/proposed/([^/]+)/approve\z}, 1], me)
      in ["DELETE", %r{\A/api/mindsets/([a-z]+)/([^/]+)\z}]
        state, name = req.path_info.match(%r{\A/api/mindsets/([a-z]+)/([^/]+)\z}).captures
        if @mindsets&.remove(state, name)
          @logger&.info("mindset #{name} (#{state}) removed by user #{me[:user_id]}")
          [204, {}, []]
        else
          json({ error: "not found" }, 404)
        end
      # Toolsets (HTTP APIs as tools): like Mindsets, Mio proposes and a
      # family member approves, declines or retires. Each carries its tools,
      # traits and credential, or why it cannot be used (error); one read
      # alone carries its definition.
      in ["GET", "/api/toolsets"] then json(toolsets: @toolsets ? @toolsets.list : [])
      in ["GET", %r{\A/api/toolsets/([a-z]+)/([^/]+)\z}]
        state, name = req.path_info.match(%r{\A/api/toolsets/([a-z]+)/([^/]+)\z}).captures
        t = @toolsets&.read(state, name)
        t ? json(toolset: t) : json({ error: "not found" }, 404)
      in ["POST", %r{\A/api/toolsets/proposed/([^/]+)/approve\z}]
        approve_toolset(req.path_info[%r{\A/api/toolsets/proposed/([^/]+)/approve\z}, 1], me)
      in ["DELETE", %r{\A/api/toolsets/([a-z]+)/([^/]+)\z}]
        state, name = req.path_info.match(%r{\A/api/toolsets/([a-z]+)/([^/]+)\z}).captures
        if @toolsets&.remove(state, name)
          @logger&.info("toolset #{name} (#{state}) removed by user #{me[:user_id]}")
          [204, {}, []]
        else
          json({ error: "not found" }, 404)
        end
      # Credentials: write only. A family member enters the value the chat
      # asked for (a credential_request message is the form); nothing
      # returns it.
      in ["GET", "/api/credentials"] then no_store(json(credentials: @credentials ? @credentials.list : []))
      in ["PUT", %r{\A/api/credentials/([a-z0-9-]+)\z}]
        set_credential(req, credential_name(req), me)
      in ["DELETE", %r{\A/api/credentials/([a-z0-9-]+)\z}]
        name = credential_name(req)
        if @credentials&.revoke(name)
          @logger&.info("credential #{name} revoked by user #{me[:user_id]}")
          credential_note(name, "#{name} was revoked by #{me[:name]}.")
          [204, {}, []]
        else
          json({ error: "not found" }, 404)
        end
      else not_found
      end
    end

    # Who is calling: {login: "user:<id>", name:, user_id:}, or nil without
    # a valid token.
    def me(env)
      user = @auth.user_for(Auth.bearer(env)) or return nil
      { login: "user:#{user["id"]}", name: user["name"], user_id: user["id"] }
    end

    # What the app shows of a task: what it works on (or what was proposed,
    # when it never got that far; a todo task's text as its question), and
    # its document's title. url_sources stays inside.
    def self.task_json(t, document_titles = {})
      content = Tasks.content(t)
      t.slice(*TASK_KEYS).merge("question" => Tasks.question(t), "queries" => Array(content["queries"]),
                                "urls" => Array(content["urls"]), "cleansed" => !t["content"].nil?,
                                "document_title" => document_titles[t["document"]])
    end

    private

    def tasks_json
      titles = @documents ? @documents.list.to_h { [_1["name"], _1["title"]] } : {}
      json(tasks: @db.tasks(limit: TASKS).map { self.class.task_json(_1, titles) })
    end

    def status_json
      {
        jobs: @db.recent_jobs(limit: JOBS).map { |j| j.slice(*JOB_KEYS).merge("kind" => old_job_kind(j)) },
        heartbeat: @heartbeat_items ? @heartbeat_items.list : [],
        usage: usage_json
      }
    end

    # A job's kind, as apps before API 4 read it: chat / heartbeat /
    # reminder / report / research.
    def old_job_kind(j)
      return "chat" if j["message_id"].to_i.positive?
      return "research" unless Mindsets::INSIDE.key?(j["mindset"])
      return "report" if j["answer_as"] == "verdict"
      task = (id = DB.task_id(j["payload"] && JSON.parse(j["payload"]))) && @db.task(id)
      return "heartbeat" unless task
      task["kind"] == "todo" ? "reminder" : "report"
    rescue JSON::ParserError
      "heartbeat"
    end

    # What the models cost, from the inferences recorded: this month (local
    # time) and in all. Calls whose cost is unknown are counted apart and
    # left out of the total. links: the services' own usage pages.
    def usage_json
      now = @clock.call
      month_start = Time.new(now.year, now.month, 1).iso8601(3)
      period = lambda do |since|
        models = @db.usage_by_model(since: since)
        costs = models.filter_map { _1["cost_usd"] }
        { since: since, calls: models.sum { _1["calls"] }, cost_usd: costs.empty? ? nil : costs.sum,
          unpriced_calls: models.sum { _1["calls"] - _1["priced_calls"] }, models: models }
      end
      { month: period.(month_start), all: period.(nil), links: @usage_links }
    end

    # Log lines, newest first: all of them, or one session's (session=).
    # before= pages back, after= catches up; limit= up to MAX_LOGS. sessions
    # says what each session among the lines is (Sessions#summaries).
    def logs_json(params)
      int = ->(key) { params[key].to_s.match?(/\A\d+\z/) ? params[key].to_i : nil }
      limit = (int.("limit") || LOGS).clamp(1, MAX_LOGS)
      # A session joined into another: its lines are there now.
      lines = @db.logs(session: @sessions.resolve(int.("session")), before: int.("before"), after: int.("after"), limit: limit)
      { logs: lines.map { _1.slice(*LOG_KEYS) }, sessions: @sessions.summaries(lines.map { _1["session"] }) }
    end

    # The sign-in page and its calls (see Auth). The page's POSTs must come
    # from the page itself (Origin).
    def auth_route(req)
      if req.get? && (file = AUTH_FILES[req.path_info])
        body = File.read(File.join(__dir__, "auth", file[0]))
        return [200, AUTH_PAGE_HEADERS.merge("content-type" => file[1]), [body]]
      end
      return not_found unless req.post?
      unless req.get_header("HTTP_ORIGIN") == @auth.origin
        return no_store(json({ error: "Open this page from the server's address (#{@auth.origin})" }, 403))
      end

      body = (JSON.parse(req.body.read) rescue nil)
      return no_store(json({ error: "The request could not be read" }, 400)) unless body.is_a?(Hash)
      result = case req.path_info
               when "/auth/login/options" then @auth.login_options(app_challenge: body["app_challenge"])
               when "/auth/login/verify" then @auth.login_verify(ceremony: body["ceremony"], credential: body["credential"])
               when "/auth/register/options"
                 @auth.register_options(app_challenge: body["app_challenge"], invite: body["invite"], name: body["name"])
               when "/auth/register/verify" then @auth.register_verify(ceremony: body["ceremony"], credential: body["credential"])
               else return not_found
               end
      no_store(json(result))
    rescue Auth::Error => e
      @logger&.info("auth: #{req.path_info} refused: #{e.message}")
      no_store(json({ error: e.message }, 400))
    rescue StandardError => e
      # A malformed credential: the gem raises all sorts.
      @logger&.warn("auth: #{req.path_info} failed: #{e.class}: #{e.message}")
      no_store(json({ error: "The passkey could not be verified" }, 400))
    end

    # POST /api/auth/token {code, verifier} -> {token, me}.
    def exchange_token(req)
      body = (JSON.parse(req.body.read) rescue nil)
      return no_store(json({ error: "bad request" }, 400)) unless body.is_a?(Hash)
      r = @auth.exchange(code: body["code"], verifier: body["verifier"], device: body["device"])
      user = r["user"]
      @logger&.info("signed in: user #{user["id"]}")
      no_store(json(token: r["token"], me: { login: "user:#{user["id"]}", name: user["name"], user_id: user["id"] }))
    rescue Auth::Error => e
      no_store(json({ error: e.message }, 400))
    end

    # The path is binary; the DB compares names as text.
    def credential_name(req) = req.path_info[%r{([a-z0-9-]+)\z}, 1].dup.force_encoding(Encoding::UTF_8)

    # PUT {value, expires_at?}. The value is never logged nor echoed.
    def set_credential(req, name, me)
      return json({ error: "not found" }, 404) unless @credentials&.slot(name)
      body = (JSON.parse(req.body.read) rescue nil)
      return json({ error: "bad request" }, 400) unless body.is_a?(Hash)
      @credentials.set(name, body["value"], by: me[:name], expires_at: body["expires_at"])
      @logger&.info("credential #{name} set by user #{me[:user_id]}")
      credential_note(name, "#{name} was set by #{me[:name]}.")
      no_store(json(credential: @credentials.list.find { _1["name"] == name }))
    rescue Credentials::Error => e
      json({ error: e.message }, 422)
    end

    # For the family in the chat (not history for the model).
    def credential_note(name, text)
      msg = @db.add_message(role: "assistant", kind: "credential_note", credential: name, content: text)
      @hub&.publish("message", msg)
    end

    # Checked again as it is moved; 422 with why, when it does not pass.
    def approve_toolset(name, me)
      return json({ error: "not found" }, 404) unless @toolsets&.read("proposed", name)
      @toolsets.approve(name, by: me[:name])
      @logger&.info("toolset #{name} approved by user #{me[:user_id]}")
      json(toolset: @toolsets.read("active", name))
    rescue HTTPToolset::Error => e
      json({ error: e.message }, 422)
    end

    # Checked again as it is moved; 422 with why, when it does not pass.
    def approve_mindset(name, me)
      return json({ error: "not found" }, 404) unless @mindsets&.read("proposed", name)
      @mindsets.approve(name, by: me[:name])
      @logger&.info("mindset #{name} approved by user #{me[:user_id]}")
      json(mindset: @mindsets.read("active", name))
    rescue ArgumentError => e
      json({ error: e.message }, 422)
    end

    def not_found = [404, { "content-type" => "text/plain" }, ["not found"]]

    def no_store(res)
      res[1]["cache-control"] = "no-store"
      res
    end

    def post_message(req, me)
      body = JSON.parse(req.body.read) rescue {}
      content = body["content"].to_s.strip
      return json({ error: "empty" }, 400) if content.empty?
      return json({ error: "too long" }, 413) if content.length > MAX_MESSAGE_CHARS

      msg = @db.add_message(role: "user", content: content, speaker: me[:login], speaker_name: me[:name], user_id: me[:user_id])
      @db.enqueue(msg["id"])
      # The instant, LLM-free acknowledgement.
      ack = @db.add_message(role: "assistant", kind: "ack", content: @persona.ack, reply_to: msg["id"])
      @hub.publish("message", msg)
      @hub.publish("message", ack)
      @worker.wake
      @worker.publish_status
      json({ message: msg, ack: ack }, 201)
    end

    def events
      headers = { "content-type" => "text/event-stream", "cache-control" => "no-cache", "x-accel-buffering" => "no" }
      [200, headers, SSEBody.new(@hub)]
    end

    def json(obj, status = 200) = [status, { "content-type" => "application/json; charset=utf-8" }, [JSON.generate(obj)]]
  end

  class SSEBody
    PING_SECONDS = 15

    # Set from a signal handler when the server starts shutting down (see
    # config/puma.rb). Only a flag: Mutex is not allowed in trap context.
    @stopping = false
    class << self
      attr_accessor :stopping
    end

    def initialize(hub) = @hub = hub

    # Ends by itself once shutdown begins; otherwise the server would wait
    # for this never-ending response.
    def each
      q = @hub.subscribe
      yield "retry: 3000\n\n"
      yield frame("status", @hub.status)
      idle = 0
      until self.class.stopping
        ev = q.pop(timeout: 1)
        if ev
          idle = 0
          yield frame(*ev)
        elsif (idle += 1) >= PING_SECONDS
          idle = 0
          yield ": ping\n\n"
        end
      end
    ensure
      @hub.unsubscribe(q) if q
    end

    private

    def frame(event, data) = "event: #{event}\ndata: #{JSON.generate(data)}\n\n"
  end
end
