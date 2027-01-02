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
  # GET /health needs no sign-in either: a monitor or a reverse proxy asks
  # it to see that the server is up (it tells nothing else).
  class App
    # The API level, for apps released separately from the server.
    # API_VERSION goes up by one when the API changes in a way an app sees;
    # what changed is listed below. Nothing is kept for older apps: an app
    # follows the server. MIN_APP_API stays at 1, so no app is told to
    # update.
    # 2: the chat is the record (GET /api/records, SSE record); messages and
    # their kinds are gone.
    # 3: Mindsets are made, changed and removed by the user
    # (/api/mindsets/<name>); there are no proposals of them any more. A
    # record has no origin nor silent (see records_json), a task no origin.
    # 4: the chat may ask the users to choose (an ask_choice call with no
    # result yet); POST /api/choices answers it.
    # 5: a Mindset and an active toolset have a status (ready / pending, and
    # why: pending); a key asked for can be declined (POST
    # /api/credentials/<name>/decline), and its state may be declined.
    # 6: there are no jobs to show any more (they are in memory only):
    # GET /api/status gives tasks (the latest, each with what its session's
    # inferences add up to) instead of jobs, and its chat no job; a record
    # and a log line have no job_id; a session in /api/logs is of kind chat
    # or task.
    # 7: every id (a record's, a session's, a task's, a log line's...) is a
    # UUIDv7 string, not a number; after= / before= / session= take them.
    # 8: a choice (POST /api/choices) is kept as a user record with no
    # content, the choice in hidden_from_models ({call, response: {fields:
    # {option}}}: a Response, Records.response), and that is the record given
    # back; the ask_choice call gets its result later, when the chat goes
    # on (a tool record, as before). A key is no longer declined in the app
    # (POST /api/credentials/<name>/decline is gone: the users say so in
    # the chat), and a credential's status is none / requested / set /
    # expired (no revoked nor declined); requested means a task waits for
    # it now. A value can be entered for any declared credential, asked for
    # or not.
    # 9: what a waiting call asks the users for is read by its id (GET
    # /api/asking/<tool_call_id>: {kind, ...}), and the calls that ask now
    # are listed (GET /api/asking): choice (ask_choice), question
    # (ask_user), credential (request_credential).
    # 10: those are requests: GET /api/requests/<tool_call_id> gives
    # {request: {tool_call_id, task, kind, ...}} and GET /api/requests
    # gives {requests: [...]}. /api/asking is gone.
    # 11: a call may ask leave to send something outside (kind declassify:
    # {found, to, texts}); POST /api/declassify {tool_call_id, allow}
    # answers it, kept as a user record with no content in the chat, as a
    # choice is. An event of kind declassify_asked says one asks.
    # 12: a call may ask what to do with what it took in from outside that
    # reads as instructions to a model (kind endorse: {found, from, text,
    # choices}); POST /api/endorse {tool_call_id, choice: drop / rewrite /
    # accept, text: with rewrite, what is taken in in its place} answers
    # it, kept as the choice is (the text only with the call). An event of
    # kind endorse_asked says one asks.
    # 13: a task's job may have the users judge the whole task
    # (declassify_task, endorse_task): a request of kind declassify or
    # endorse with scope task, whose texts are everything in the task (for
    # endorse, text is them joined). Its choices are drop / accept only
    # (POST /api/endorse refuses rewrite with 400); declassify's is
    # answered as before. Its event (declassify_asked, endorse_asked) has
    # scope task in its body too.
    API_VERSION = 13
    MIN_APP_API = 1

    MAX_MESSAGE_CHARS = 4000
    RECORDS = 100
    MAX_RECORDS = 500

    TASKS = 100
    RECENT_TASKS = 30
    TASK_KEYS = %w[id status error mindset created_at finished_at].freeze
    RECENT_TASK_KEYS = %w[id mindset status error created_at started_at finished_at session_id inferences input_tokens output_tokens
                          generation_ms].freeze
    LOGS = 200
    MAX_LOGS = 1000
    LOG_KEYS = %w[id created_at level session_id text].freeze
    # The sign-in page's files (public/), served at these paths.
    PUBLIC_DIR = File.expand_path("../../public", __dir__)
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

    # sessions: a Sessions (for /api/logs). chats: the user's chat (Chats),
    # where a user message goes. clock: now, for the usage's month.
    # usage_links: [{"llm", "url"}], each endpoint's own usage page
    # (llms.<name>.usage, checked to be http(s) by Config).
    # auth: an Auth (required). mindsets: a Mindsets::Store. credentials: a
    # Credentials::Store. toolsets: an HTTPToolset::Store. setup: a Setup,
    # which tells the chat as a key is entered or removed (Mio.boot makes
    # the one the Tools share). tools: the Tools, for what a waiting call
    # asks (/api/requests).
    def initialize(db:, hub:, worker:, persona:, auth:, chats: nil, documents: nil, sessions: nil,
                   clock: -> { Time.now }, usage_links: [], logger: nil, mindsets: nil, credentials: nil, toolsets: nil, setup: nil,
                   tools: nil)
      @db = db
      @sessions = sessions || Sessions.new(db: db)
      @chats = chats || Chats.new(db: db, sessions: @sessions, hub: hub, on_input: -> { worker&.wake })
      @toolsets = toolsets
      @tools = tools
      @mindsets = mindsets
      @credentials = credentials
      @setup = setup
      @clock = clock
      @usage_links = usage_links
      @auth = auth
      @logger = logger
      @hub = hub
      @worker = worker
      @persona = persona
      @documents = documents
    end

    def call(env)
      req = Rack::Request.new(env)
      return auth_route(req) if req.path_info.start_with?("/auth/")
      return exchange_token(req) if [req.request_method, req.path_info] == ["POST", "/api/auth/token"]
      return no_store(json(api: API_VERSION, min_app_api: MIN_APP_API)) if [req.request_method, req.path_info] == ["GET", "/api/version"]
      return no_store(json(status: "ok")) if [req.request_method, req.path_info] == ["GET", "/health"]

      me = me(env)
      return json({ error: "unauthorized", sign_in: "/auth/login" }, 401) if me.nil? && req.path_info.start_with?("/api/")

      case [req.request_method, req.path_info]
      in ["GET", "/api/session"]
        json(me: me, persona: { name: @persona.name, avatar: @persona.avatar })
      in ["DELETE", "/api/auth/token"]
        @auth.sign_out(Auth.bearer(env))
        @logger&.info("signed out: user #{me[:user_id]}")
        [204, {}, []]
      # The signed-in user's devices; another of them can be signed out.
      in ["GET", "/api/auth/devices"]
        no_store(json(devices: @auth.devices(me[:user_id], current_token: Auth.bearer(env))))
      in ["DELETE", %r{\A/api/auth/devices/([0-9a-f-]+)\z}]
        # The path is binary: as such, SQLite would take the id for a BLOB.
        id = req.path_info[%r{([0-9a-f-]+)\z}, 1].dup.force_encoding(Encoding::UTF_8)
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
      # The chat is the record: every user message, every answer, tool
      # call and result (Records). The app draws it: a tool call as a card
      # (start_task: a task started), an event (fetch_events) as what
      # happened (credential_requested: a card to enter it in, as for any
      # credential GET /api/credentials says was asked for). An answer with
      # no content (also one that chose to say nothing) is not shown; a user
      # message is a user record, what Mio said an assistant record with
      # content.
      in ["GET", "/api/records"] then json(records_json(req.params))
      in ["POST", "/api/messages"] then post_message(req, me)
      # The chat's ask_choice (a call whose record has no result yet) is
      # answered: {tool_call_id, choice: an option's name} becomes its
      # result, and the chat goes on. 409 when the chat is not waiting for
      # it, 422 for an option it does not have.
      in ["POST", "/api/choices"] then post_choice(req, me)
      # A call that asks leave to send something outside (kind declassify)
      # is answered: {tool_call_id, allow: true / false}. Its job is woken
      # and its tool sends, or not. 409 when no call waits for it.
      in ["POST", "/api/declassify"] then post_declassify(req, me)
      # A call that asks what to do with what it took in (kind endorse) is
      # answered: {tool_call_id, choice: drop / rewrite / accept, text}.
      # Its job is woken and its tool gives what they chose. 400 for a
      # choice it does not take (or rewrite with no text), 409 when no call
      # waits for it.
      in ["POST", "/api/endorse"] then post_endorse(req, me)
      # What a call that waits asks the users for (Tool's request), for the
      # app to show: each kind its own way. The chat's model is told only
      # that a call asks (an event), not what: the app reads it here, by the
      # call's id. The list gives the calls that ask now ({tool_call_id,
      # task, kind}); one read alone gives what it asks. 404 for a call that
      # has its result, or asks nothing.
      in ["GET", "/api/requests"] then no_store(json(requests: @tools ? @tools.requests : []))
      in ["GET", %r{\A/api/requests/([^/]+)\z}]
        id = Rack::Utils.unescape_path(req.path_info[%r{\A/api/requests/([^/]+)\z}, 1]).dup.force_encoding(Encoding::UTF_8)
        request = @tools&.request(id)
        request ? no_store(json(request: request)) : json({ error: "not found" }, 404)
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
      # Mindsets (all but the built-in chat and router): a signed-in
      # user makes, changes and removes them. Each carries what its tools
      # may do (may, Flow) or why it cannot be used (error);
      # one read alone carries its prompt. The list also says what a Mindset
      # may name: built-in tools, toolsets and llms. A change that does not pass the
      # checks is refused (422, with why) and nothing is written.
      in ["GET", "/api/mindsets"] then json(mindsets_json)
      in ["POST", "/api/mindsets"] then save_mindset(req, nil, me)
      in ["GET", %r{\A/api/mindsets/([^/]+)\z}]
        m = @mindsets&.read(mindset_name(req))
        m ? json(mindset: m) : json({ error: "not found" }, 404)
      in ["PUT", %r{\A/api/mindsets/([^/]+)\z}] then save_mindset(req, mindset_name(req), me)
      in ["DELETE", %r{\A/api/mindsets/([^/]+)\z}]
        name = mindset_name(req)
        if @mindsets&.remove(name)
          @logger&.info("mindset #{name} removed by user #{me[:user_id]}")
          [204, {}, []]
        else
          json({ error: "not found" }, 404)
        end
      # Toolsets (HTTP APIs as tools): Mio saves one straight to active/
      # (save_toolset); one in proposed/ is used only once a user approves
      # it, and a user removes one in either state. Each carries its tools,
      # what they do (ops) and credential, or why it cannot be used (error);
      # one read alone carries its definition.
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
      # Credentials: write only. A user enters a value (one asked for by
      # request_credential, or any declared one) or removes it; the chat
      # hears of it as an event (Setup). Not entering one is said in the
      # chat. Nothing returns the value.
      in ["GET", "/api/credentials"] then no_store(json(credentials: @credentials ? @credentials.list : []))
      in ["PUT", %r{\A/api/credentials/([a-z0-9-]+)\z}]
        set_credential(req, credential_name(req), me)
      in ["DELETE", %r{\A/api/credentials/([a-z0-9-]+)\z}]
        name = credential_name(req)
        if @credentials&.revoke(name, by: me[:user_id])
          @logger&.info("credential #{name} revoked by user #{me[:user_id]}")
          @setup.key_removed(name, by: me[:name])
          [204, {}, []]
        else
          json({ error: "not found" }, 404)
        end
      else not_found
      end
    end

    # An id given in a request (a query parameter), or nil when it is none.
    # As UTF-8: a binary string would be bound as a BLOB, which no id is.
    def self.id_param(value)
      v = value.to_s.dup.force_encoding(Encoding::UTF_8)
      ID::FULL.match?(v) ? v : nil
    end

    # Who is calling: {login: "user:<id>", name:, user_id:}, or nil without
    # a valid token.
    def me(env)
      user = @auth.user_for(Auth.bearer(env)) or return nil
      { login: "user:#{user["id"]}", name: user["name"], user_id: user["id"] }
    end

    # What the app shows of a task: what it works on. url_sources stays
    # inside.
    def self.task_json(t)
      t.slice(*TASK_KEYS).merge("question" => Tasks.question(t), "urls" => Array(Tasks.content(t)["urls"]))
    end

    private

    def tasks_json
      json(tasks: @db.tasks(limit: TASKS).map { self.class.task_json(_1) })
    end

    # tasks: the latest, with what they cost. chat: how the chat stands
    # (Chats#state); nil when none is alive.
    def status_json
      {
        tasks: @db.recent_tasks(limit: RECENT_TASKS).map { _1.slice(*RECENT_TASK_KEYS) },
        usage: usage_json,
        chat: @chats.state
      }
    end

    # Records in id order: the latest (limit=, up to MAX_RECORDS), or those
    # after after=. Of the chat sessions; session= one session's (any kind).
    def records_json(params)
      int = ->(key) { params[key].to_s.match?(/\A\d+\z/) ? params[key].to_i : nil }
      id = ->(key) { self.class.id_param(params[key]) }
      limit = (int.("limit") || RECORDS).clamp(1, MAX_RECORDS)
      session = id.("session")
      { records: @db.records(after: id.("after"), session: session, chat_only: session.nil?, limit: limit).map { Records.json(_1) } }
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
      id = ->(key) { self.class.id_param(params[key]) }
      limit = (int.("limit") || LOGS).clamp(1, MAX_LOGS)
      lines = @db.logs(session: id.("session"), before: id.("before"), after: id.("after"), limit: limit)
      { logs: lines.map { _1.slice(*LOG_KEYS) }, sessions: @sessions.summaries(lines.map { _1["session_id"] }) }
    end

    # The sign-in page and its calls (see Auth). The page's POSTs must come
    # from the page itself (Origin).
    def auth_route(req)
      if req.get? && (file = AUTH_FILES[req.path_info])
        body = File.read(File.join(PUBLIC_DIR, file[0]))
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
      @credentials.set(name, body["value"], by: me[:user_id], expires_at: body["expires_at"])
      @logger&.info("credential #{name} set by user #{me[:user_id]}")
      # The chat hears of it, to tell what asked for it; never the value.
      @setup.key_entered(name, by: me[:name])
      no_store(json(credential: @credentials.list.find { _1["name"] == name }))
    rescue Credentials::Error => e
      json({ error: e.message }, 422)
    end

    # Checked again as it is moved; 422 with why, when it does not pass.
    # It is pending until a setup tries it (Setup#toolset_saved).
    def approve_toolset(name, me)
      return json({ error: "not found" }, 404) unless @toolsets&.read("proposed", name)
      @toolsets.approve(name, by: me[:name])
      @setup&.toolset_saved(name)
      @logger&.info("toolset #{name} approved by user #{me[:user_id]}")
      json(toolset: @toolsets.read("active", name))
    rescue HTTPToolset::Error => e
      json({ error: e.message }, 422)
    end

    def mindset_name(req) = Rack::Utils.unescape_path(req.path_info[%r{\A/api/mindsets/([^/]+)\z}, 1]).dup.force_encoding(Encoding::UTF_8)

    def mindsets_json
      return { mindsets: [], tools: [], toolsets: [] } unless @mindsets
      { mindsets: @mindsets.list, tools: @mindsets.tool_names, toolsets: @mindsets.toolset_names }
    end

    # POST {name, description, prompt, tools?, toolsets?, max_tool_steps?,
    # timeout_seconds?} makes one (201); PUT the same without name replaces
    # what it is (a field left out is unset). 422 with why, when it does
    # not pass or the name is taken.
    def save_mindset(req, name, me)
      return json({ error: "not found" }, 404) unless @mindsets
      body = (JSON.parse(req.body.read) rescue nil)
      return json({ error: "bad request" }, 400) unless body.is_a?(Hash)
      if name
        return json({ error: "name: it is in the path" }, 422) if body.key?("name") && body["name"] != name
        m = @mindsets.update(name, body.except("name"), by: me[:name]) or return json({ error: "not found" }, 404)
        @logger&.info("mindset #{name} changed by user #{me[:user_id]}")
        json(mindset: m)
      else
        m = @mindsets.create(body["name"], body.except("name"), by: me[:name])
        @logger&.info("mindset #{m["name"]} made by user #{me[:user_id]}")
        json({ mindset: m }, 201)
      end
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

      # That it was received is the status (chat.state), not a message.
      rec = @chats.post_message(content, user_id: me[:user_id], speaker_name: me[:name])
      @worker.publish_status
      json({ record: Records.json(rec) }, 201)
    end

    def post_choice(req, me)
      body = (JSON.parse(req.body.read) rescue nil)
      return json({ error: "bad request" }, 400) unless body.is_a?(Hash)
      return json({ error: "not found" }, 404) unless @tools
      rec = @tools.choice_answer(body["tool_call_id"], body["choice"], speaker_name: me[:name], user_id: me[:user_id])
      @worker.publish_status
      json({ record: Records.json(rec) }, 201)
    rescue Tools::NotWaiting => e
      json({ error: e.message }, e.is_a?(Tools::NoOption) ? 422 : 409)
    end

    def post_declassify(req, me)
      body = (JSON.parse(req.body.read) rescue nil)
      return json({ error: "bad request" }, 400) unless body.is_a?(Hash) && [true, false].include?(body["allow"])
      return json({ error: "not found" }, 404) unless @tools
      rec = @tools.declassify_answer(body["tool_call_id"].to_s, body["allow"],
                                     speaker_name: me[:name], user_id: me[:user_id])
      @worker&.publish_status
      json({ record: Records.json(rec) }, 201)
    rescue Tools::NotWaiting => e
      json({ error: e.message }, 409)
    end

    def post_endorse(req, me)
      body = (JSON.parse(req.body.read) rescue nil)
      return json({ error: "bad request" }, 400) unless body.is_a?(Hash) && (body["text"].nil? || body["text"].is_a?(String))
      return json({ error: "too long" }, 413) if body["text"].to_s.strip.length > MAX_MESSAGE_CHARS # what they write, as a message
      return json({ error: "not found" }, 404) unless @tools
      rec = @tools.endorse_answer(body["tool_call_id"].to_s, body["choice"].to_s, text: body["text"],
                                  speaker_name: me[:name], user_id: me[:user_id])
      @worker&.publish_status
      json({ record: Records.json(rec) }, 201)
    rescue ArgumentError => e
      json({ error: e.message }, 400)
    rescue Tools::NotWaiting => e
      json({ error: e.message }, 409)
    end

    def events
      headers = { "content-type" => "text/event-stream", "cache-control" => "no-cache", "x-accel-buffering" => "no" }
      [200, headers, SSEBody.new(@hub)]
    end

    def json(obj, status = 200) = [status, { "content-type" => "application/json; charset=utf-8" }, [JSON.generate(obj)]]
  end
end
