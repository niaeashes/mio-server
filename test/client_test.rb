require_relative "test_helper"
require "rack/mock"
require "stringio"
load File.expand_path("../bin/client", __dir__)

# bin/client: the MCP server on stdio that plays the app against the API.
class ClientTest < Minitest::Test
  include TestHelpers

  # MioClient::API, but calling the App in process instead of over HTTP.
  class RackAPI
    def initialize(app, token) = (@app, @token = app, token)

    def call(method, path, body = nil)
      env = { method: method, "HTTP_AUTHORIZATION" => "Bearer #{@token}" }
      env[:input] = JSON.generate(body) if body
      status, h, res = @app.call(Rack::MockRequest.env_for(path, env))
      text = res.join
      [status, h["content-type"].to_s.include?("json") ? JSON.parse(text) : text]
    end
  end

  def setup
    @db = Mio::DB.new(":memory:")
    @auth = Mio::Auth.new(db: @db, origin: ORIGIN, client_tokens: true)
    @user, = sign_in_user(@db)
    worker = Struct.new(:x) { def wake; end; def publish_status; end }.new
    @chats = chats_for(@db)
    @app = Mio::App.new(db: @db, hub: Mio::Hub.new, worker: worker, persona: persona, auth: @auth, chats: @chats)
    @token = @auth.issue_token(@user["id"], device: "bin/client")
    @now = 0
    # Each wait: what @on_sleep does (the worker answering).
    @tools = MioClient::Tools.new(RackAPI.new(@app, @token), clock: -> { @now }, sleeper: lambda { |s|
      @now += s
      @on_sleep&.call
    })
  end

  def rpc(*msgs)
    out = StringIO.new
    MioClient::Server.new(@tools, input: StringIO.new(msgs.map { JSON.generate(_1) + "\n" }.join), output: out).run
    out.string.lines.map { JSON.parse(_1) }
  end

  def tool(name, args)
    res = rpc({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: args } }).first["result"]
    [JSON.parse(res["content"][0]["text"]), res["isError"]]
  rescue JSON::ParserError
    [res["content"][0]["text"], res["isError"]]
  end

  def test_issued_token_signs_in_as_the_user
    assert_equal({ "id" => @user["id"], "name" => "Emma" }, @auth.user_for(@token))
    assert_includes @auth.devices(@user["id"], current_token: nil).map { _1["device"] }, "bin/client"
  end

  # Accepted only while the server runs with DEBUG=1 (they work again once
  # it does); passkey sign-ins are not affected.
  def test_client_tokens_need_the_flag
    assert Mio::Auth.client_tokens?("DEBUG" => "1")
    [{}, { "DEBUG" => "0" }, { "DEBUG" => "true" }].each { refute Mio::Auth.client_tokens?(_1) }

    off = Mio::Auth.new(db: @db, origin: ORIGIN)
    refute off.client_tokens?
    assert_nil off.user_for(@token)
    assert_nil off.user_for(off.issue_token(@user["id"]))
    app = Mio::App.new(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona, auth: off)
    assert_equal 401, app.call(Rack::MockRequest.env_for("/api/session", "HTTP_AUTHORIZATION" => "Bearer #{@token}"))[0]
    _, token = sign_in_user(@db, "Liam")
    assert_equal "Liam", off.user_for(token)["name"]
  end

  # Without a token, the client makes one in the DB: for the user
  # of that name, made when missing, and kept in the file for the next run.
  def test_setup_makes_a_user_and_a_token
    _, err = capture_io { setup_in_a_temporary_db }
    assert_includes err, "bin/client: made a token of Debug"
  end

  def setup_in_a_temporary_db
    Dir.mktmpdir do |dir|
      config = Mio::Config.new(config_values("db" => File.join(dir, "mio.sqlite3")))
      file = File.join(dir, "data", "client.token")
      token = MioClient::Setup.token(file: file, config: config)
      assert_equal token, File.read(file).strip
      assert_equal 0o600, File.stat(file).mode & 0o777
      db = Mio::DB.new(config.db_path)
      on = Mio::Auth.new(db: db, origin: ORIGIN, client_tokens: true)
      assert_equal "Debug", on.user_for(token)["name"]

      # The same member again, or another one by name.
      assert_equal "Debug", on.user_for(MioClient::Setup.token(file: file, config: config))["name"]
      assert_equal "Emma", on.user_for(MioClient::Setup.token(file: file, name: "Emma", config: config))["name"]
      assert_equal %w[Debug Emma], db.users.map { _1["name"] }

      # The API reads the file, and asks for one only when there is none.
      made = 0
      api = MioClient::API.new(env: { "MIO_TOKEN_FILE" => file }, setup: -> { made += 1; "new" })
      assert_equal File.read(file).strip, api.token
      File.delete(file)
      assert_equal "new", api.token
      assert_equal 1, made
      assert_equal "given", MioClient::API.new(env: { "MIO_TOKEN" => "given" }, setup: -> { flunk }).token
    end
  end

  # The long-running client makes it in a process of its own (bin/client
  # token), with the server's code and schema of now.
  def test_token_is_made_in_a_process_of_its_own
    Dir.mktmpdir do |dir|
      config = File.join(dir, "mio.yml")
      File.write(config, YAML.dump(config_values("db" => File.join(dir, "mio.sqlite3"))))
      file = File.join(dir, "client.token")
      before = ENV["MIO_CONFIG"]
      ENV["MIO_CONFIG"] = config
      token = nil
      _, err = capture_io { token = MioClient::API.new(env: { "MIO_TOKEN_FILE" => file, "MIO_CLIENT_USER" => "Emma" }).token }
      assert_includes err, "bin/client: made a token of Emma"
      assert_equal token, File.read(file).strip
      on = Mio::Auth.new(db: Mio::DB.new(File.join(dir, "mio.sqlite3")), origin: ORIGIN, client_tokens: true)
      assert_equal "Emma", on.user_for(token)["name"]

      # What went wrong there is told here.
      File.write(config, "auth: [")
      error = assert_raises(MioClient::Error) do
        capture_io { MioClient::Setup.token_in_a_process(file: File.join(dir, "other.token"), name: "Emma") }
      end
      assert_match(/\Acould not make a token: .*mio\.yml/, error.message)
    ensure
      ENV["MIO_CONFIG"] = before
    end
  end

  def test_handshake_and_tool_list
    init, list, = rpc({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-03-26" } },
                      { jsonrpc: "2.0", method: "notifications/initialized" },
                      { jsonrpc: "2.0", id: 2, method: "tools/list" },
                      { jsonrpc: "2.0", id: 3, method: "nope" })
    assert_equal "2025-03-26", init["result"]["protocolVersion"]
    assert_equal %w[send_message get_records api], list["result"]["tools"].map { _1["name"] }
    assert_equal(-32_601, rpc({ jsonrpc: "2.0", id: 3, method: "nope" }).first["error"]["code"])
  end

  # Read as UTF-8 even when the locale says US-ASCII (a host that starts it
  # without LANG).
  def test_reads_utf8_whatever_the_locale
    line = JSON.generate({ jsonrpc: "2.0", id: 1, method: "tools/call",
                           params: { name: "send_message", arguments: { content: "こんにちは", wait_seconds: 0 } } })
    out = StringIO.new
    MioClient::Server.new(@tools, input: StringIO.new("#{line}\n".b.force_encoding(Encoding::US_ASCII)), output: out).run
    res = JSON.parse(JSON.parse(out.string)["result"]["content"][0]["text"])
    assert_equal "こんにちは", res["record"]["content"]
  end

  # A message that fails is answered with an error and the next one is still
  # read: the host does not start the client again once it has ended.
  def test_keeps_reading_after_a_bad_message
    out = StringIO.new
    lines = ["not json", "\xFF\xFE{}".b, JSON.generate({ jsonrpc: "2.0", id: 1, method: "initialize", params: [] }),
             JSON.generate({ jsonrpc: "2.0", id: 2, method: "ping" })]
    _, err = capture_io { MioClient::Server.new(@tools, input: StringIO.new(lines.map { "#{_1}\n".b }.join), output: out).run }
    assert_includes err, "bin/client: TypeError"
    parse1, parse2, bad, ping = out.string.lines.map { JSON.parse(_1) }
    assert_equal [-32_700, -32_700], [parse1, parse2].map { _1["error"]["code"] }
    assert_equal [1, -32_603], [bad["id"], bad["error"]["code"]]
    assert_equal({ "jsonrpc" => "2.0", "id" => 2, "result" => {} }, ping)
  end

  # The chat answers, as the worker would: a tool call, its result, the answer; then it waits.
  def answer_as_the_worker(text, fail: false)
    lambda do
      job = @db.claim_job or return
      if fail
        @db.finish_job(job["id"], status: "failed", error: "x")
        next
      end
      s = job["session"]
      @db.add_record(session_id: s, role: "assistant", content: "",
                     tool_calls: [{ "id" => "c", "function" => { "name" => "status", "arguments" => {} } }])
      @db.add_record(session_id: s, role: "tool", content: "ok", tool_call_id: "c", name: "status")
      @db.add_record(session_id: s, role: "assistant", content: text)
      @db.rest_job(job["id"])
    end
  end

  def test_send_message_waits_for_the_reply
    @on_sleep = answer_as_the_worker("Hello, Emma")
    res, error = tool("send_message", { content: "Hi" })
    refute error
    assert res["replied"]
    assert_equal "waiting", res["state"]
    assert_equal ["user", "Emma"], res["record"].values_at("role", "speaker_name")
    assert_equal [["assistant", ""], ["tool", "ok"], ["assistant", "Hello, Emma"]], res["records"].map { _1.values_at("role", "content") }

    # It failed: that is settled too, with the state.
    @on_sleep = answer_as_the_worker(nil, fail: true)
    res, = tool("send_message", { content: "Again" })
    assert res["replied"]
    assert_equal "failed", res["state"]
    assert_empty res["records"]

    # Nothing happens: gives up after wait_seconds.
    @on_sleep = nil
    res, = tool("send_message", { content: "And again", wait_seconds: 3 })
    refute res["replied"]
    assert_equal "queued", res["state"]

    res, error = tool("send_message", { content: " " })
    assert error
    assert_equal 400, res["status"]
  end

  def test_get_records_and_api
    last = exchange(@db, @chats, "one", "two")
    last = @db.last_record(last["session_id"])
    assert_equal %w[one two], tool("get_records", {})[0]["records"].map { _1["content"] }
    assert_empty tool("get_records", { after: last["id"], wait_seconds: 2 })[0]["records"]
    assert_equal 2, @now

    res, error = tool("api", { method: "GET", path: "/api/session" })
    refute error
    assert_equal "Emma", res["response"]["me"]["name"]
    res, error = tool("api", { method: "GET", path: "/api/documents/checked/nothing" })
    assert error
    assert_equal 404, res["status"]
    assert_equal ["/api/events is a never-ending stream; use get_records", true], tool("api", { method: "GET", path: "/api/events" })
    assert tool("api", { method: "GET", path: "/auth/login" })[1]
  end
end
