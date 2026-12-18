require_relative "test_helper"
require "stringio"

class CredentialsTest < Minitest::Test
  include TestHelpers
  C = Mio::Credentials

  KEY = "tvly-0123456789abcdef"
  SLOT = C::Slot.new(name: "tavily", toolset: "web", purpose: "Web search", origin: "https://api.tavily.com")

  def setup
    @db = Mio::DB.new(":memory:")
    @dir = Dir.mktmpdir
    @now = Time.now
    @store = C::Store.new(db: @db, cipher: C::Cipher.new("k" * 32), slots: [SLOT], clock: -> { @now })
  end

  def teardown = FileUtils.rm_rf(@dir)

  def set_key
    @store.request("tavily")
    @store.set("tavily", KEY, by: "Emma")
  end

  # A stand-in for Net::HTTP.start: records where it went and what it sent.
  FakeHTTP = Struct.new(:sent, :reply) do
    def request(req)
      sent << req
      Struct.new(:code, :body).new("200", reply)
    end
  end

  def with_http(reply = "{}")
    sent = []
    hosts = []
    original = Net::HTTP.method(:start)
    Net::HTTP.define_singleton_method(:start) do |host, port, **_opts, &blk|
      hosts << [host, port]
      blk.call(FakeHTTP.new(sent, reply))
    end
    yield
    [hosts, sent]
  ensure
    Net::HTTP.define_singleton_method(:start, original)
  end

  def test_slots_are_fixed_in_code
    assert_raises(ArgumentError) { C::Slot.new(name: "x", toolset: "t", purpose: "p", origin: "http://api.example") }
    assert_raises(ArgumentError) { C::Slot.new(name: "x", toolset: "t", purpose: "p", origin: "https://api.example/path") }
    assert_raises(ArgumentError) { C::Slot.new(name: "x", toolset: "t", purpose: "p", origin: "https://a.example", header: "X\r\nY") }
    assert_raises(ArgumentError) { C::Slot.new(name: "x", toolset: "t", purpose: "p", origin: "https://a.example", use: "env") }
    assert_equal ["tavily"], TAVILY.toolset.credentials
  end

  def test_the_cipher_binds_the_value_to_its_use
    c = C::Cipher.new("k" * 32)
    blob = c.encrypt(KEY, "tavily\n{\"origin\":\"https://api.tavily.com\"}")
    refute_includes Base64.decode64(blob), KEY
    assert_equal KEY, c.decrypt(blob, "tavily\n{\"origin\":\"https://api.tavily.com\"}")
    assert_nil c.decrypt(blob, "tavily\n{\"origin\":\"https://evil.example\"}")
    assert_nil C::Cipher.new("j" * 32).decrypt(blob, "tavily\n{\"origin\":\"https://api.tavily.com\"}")
  end

  def test_the_key_comes_from_the_environment_or_a_file_made_for_it
    path = File.join(@dir, "keys", "credentials.key")
    a = C::Cipher.load(env: {}, path: path)
    assert_equal 0o600, File.stat(path).mode & 0o777
    assert_equal "x", C::Cipher.load(env: {}, path: path).decrypt(a.encrypt("x", ""), "") # the same key next time
    env_key = Base64.strict_encode64("e" * 32)
    assert_nil C::Cipher.load(env: { "MIO_CREDENTIALS_KEY" => env_key }, path: path).decrypt(a.encrypt("x", ""), "")
    assert_raises(C::Error) { C::Cipher.load(env: { "MIO_CREDENTIALS_KEY" => "short" }, path: path) }
  end

  def test_a_value_is_entered_only_for_a_slot_that_was_asked_for
    assert_nil @store.request("unknown")
    assert_raises(C::Error) { @store.set("tavily", KEY, by: "Emma") } # not asked for
    assert_equal "requested", @store.request("tavily")["status"]
    assert_raises(C::Error) { @store.set("tavily", "", by: "Emma") }
    assert_raises(C::Error) { @store.set("tavily", "#{KEY}\r\nX-Evil: 1", by: "Emma") }
    assert_raises(C::Error) { @store.set("tavily", KEY, by: "Emma", expires_at: "tomorrow") }
    @store.set("tavily", KEY, by: "Emma")
    listed = @store.list.first
    assert_equal ["set", "Emma", "https://api.tavily.com"], listed.values_at("status", "set_by", "origin")
    refute_includes JSON.generate(@store.list), KEY
    refute_includes JSON.generate(@db.credentials), KEY # encrypted at rest
    assert_equal "set", @store.request("tavily")["status"] # asking again keeps a set one
  end

  def test_it_goes_only_as_a_header_to_its_origin_for_its_toolset
    set_key
    assert_raises(C::Error) { @store.header_for("tavily", url: "https://api.tavily.com/search", toolset: "mail", tool: "x") }
    %w[http://api.tavily.com/search https://api.tavily.com.evil.example/ https://api.tavily.com:8443/ https://user@api.tavily.com/].each do |url|
      assert_raises(C::Error, url) { @store.header_for("tavily", url: url, toolset: "web", tool: "web_search") }
    end
    assert_empty @db.audit(kind: "credential_used")
    session, task = Mio::ID.new, Mio::ID.new
    header = Mio::Inferences.with(session: session, task: task, tool_call: "call_1") do
      @store.header_for("tavily", url: "https://API.tavily.com/search", toolset: "web", tool: "web_search")
    end
    assert_equal ["Authorization", "Bearer #{KEY}"], header
    use = @db.audit(kind: "credential_used").first
    assert_equal({ "name" => "tavily", "toolset" => "web", "tool" => "web_search", "origin" => "https://api.tavily.com" }, use["detail"])
    assert_equal [session, task, "call_1"], use.values_at("session", "task_id", "tool_call_id")
    refute_nil @store.list.first["last_used_at"]
  end

  def test_expired_revoked_or_tampered_is_not_used
    set_key
    @store.set("tavily", KEY, by: "Emma", expires_at: (@now + 60).iso8601)
    @now += 120
    assert_equal "expired", @store.list.first["status"]
    assert_raises(C::Error) { @store.header_for("tavily", url: "https://api.tavily.com/", toolset: "web", tool: "t") }
    @now -= 120

    # Pointing it elsewhere in the DB makes it unreadable, not re-pointed.
    @store.set("tavily", KEY, by: "Emma")
    file_db = Mio::DB.new(File.join(@dir, "c.sqlite3"))
    store = C::Store.new(db: file_db, cipher: C::Cipher.new("k" * 32), slots: [SLOT])
    store.request("tavily")
    store.set("tavily", KEY, by: "Emma")
    SQLite3::Database.new(File.join(@dir, "c.sqlite3")).execute("UPDATE credentials SET spec = replace(spec, 'api.tavily.com', 'evil.example')")
    e = assert_raises(C::Error) { store.header_for("tavily", url: "https://api.tavily.com/", toolset: "web", tool: "t") }
    assert_includes e.message, "another use"

    assert @store.revoke("tavily")
    refute @store.revoke("tavily")
    assert_nil @db.credential("tavily")["secret"]
    assert_raises(C::Error) { @store.header_for("tavily", url: "https://api.tavily.com/", toolset: "web", tool: "t") }
    assert_equal "requested", @store.request("tavily")["status"] # asked again after revoking
  end

  def test_http_puts_it_on_the_wire_only_to_its_origin
    set_key
    http = C::HTTP.new(@store, toolset: "web")
    hosts, sent = with_http("{\"ok\":true}") do
      code, body = http.request("POST", "https://api.tavily.com/search", json: { "query" => "q" }, credential: "tavily", tool: "web_search")
      assert_equal [200, "{\"ok\":true}"], [code, body]
    end
    assert_equal [["api.tavily.com", 443]], hosts
    assert_equal "Bearer #{KEY}", sent.first["Authorization"]
    refute_includes sent.first.body, KEY
    hosts, = with_http do
      assert_raises(C::Error) { http.request("POST", "https://evil.example/", json: {}, credential: "tavily", tool: "web_search") }
    end
    assert_empty hosts
  end

  def test_tavily_uses_the_credential_when_set
    store = C::Store.new(db: @db, cipher: C::Cipher.new("k" * 32), slots: [TAVILY.slot])
    client = Mio::HTTPToolset::Client.new(TAVILY, credentials: store)
    assert_raises(Mio::HTTPToolset::Error) { client.call("web_search", { "query" => "q" }) } # not set yet
    store.request("tavily")
    store.set("tavily", KEY, by: "Emma")
    _, sent = with_http(JSON.generate(results: [{ title: "T", url: "https://a.example/", content: "c" }])) do
      assert_equal "T", client.call("web_search", { "query" => "q" }).first["title"]
    end
    assert_equal "Bearer #{KEY}", sent.first["Authorization"]
  end

  # --- a job asks; the chat tells; the app enters ---

  ABOUT = { "name" => "tavily", "about" => "An API key for Tavily web search. Sign up and copy it.", "url" => "https://app.tavily.com" }.freeze

  def tools = Mio::Tools.new(db: @db, credentials: @store, chats: chats_for(@db))

  # Asked for in a task's job: the chat hears of it as an event, with the
  # task, and the app shows a card for it; the call waits for the key
  # (Setup gives its result). The value never goes by a model.
  def test_a_job_asks_and_the_chat_hears_of_it
    task = @db.add_task(content: { "question" => "Set up search" })
    assert_same Mio::Tools::AWAIT, tools.call("request_credential", ABOUT, { mindset: KEYS, task_id: task["id"], message_id: 0 })
    listed = @store.list.first
    assert_equal ["requested", ABOUT["about"]], listed.values_at("status", "purpose")
    assert_equal [["credential_requested", { "credential" => "tavily", "about" => ABOUT["about"], "url" => "https://app.tavily.com",
                                             "origin" => "https://api.tavily.com", "task" => task["id"] }]],
                 @db.events.map { _1.values_at("kind", "body") }
    assert_includes tools.status, "# Credentials (ask for one with request_credential)\n1 needed by active toolsets: 1 asked for"
    # Outside a task's job, nothing waits.
    out = tools.call("request_credential", ABOUT, { mindset: KEYS })
    assert_includes out, "Asked the user for tavily"
    assert_includes out, "only to https://api.tavily.com"
  end

  def test_what_cannot_be_asked_for
    assert_includes tools.call("request_credential", ABOUT.merge("name" => "mail"), { mindset: KEYS }), "no credential named mail. The names it takes: tavily"
    assert_includes tools.call("request_credential", ABOUT.merge("about" => " "), { mindset: KEYS }), "about is empty"
    assert_includes tools.call("request_credential", ABOUT.merge("url" => "http://tavily.com"), { mindset: KEYS }), "url must be an https URL"
    assert_equal "Error: request_credential cannot be used now", tools.call("request_credential", ABOUT, {}) # not the chat's
    assert_empty @db.events
    @store.request("tavily")
    @store.set("tavily", KEY, by: "Emma")
    assert_includes tools.call("request_credential", ABOUT, { mindset: KEYS }), "already set"
    assert_empty @db.events
  end

  def test_the_app_enters_and_revokes_but_never_reads
    io = StringIO.new
    log = Mio::Logs::Recorder.new(Logger.new(io), db: @db, keep_days: 1)
    app = signed_in_app(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona, credentials: @store, logger: log)
    call = lambda do |path, method = "GET", body = nil|
      env = Rack::MockRequest.env_for(path, method: method, input: body && JSON.generate(body))
      s, _, b = app.call(env)
      [s, b.join]
    end
    assert_equal 422, call.("/api/credentials/tavily", "PUT", { value: KEY })[0] # not asked for
    @store.request("tavily")
    assert_equal 404, call.("/api/credentials/mail", "PUT", { value: KEY })[0]
    status, body = call.("/api/credentials/tavily", "PUT", { value: KEY })
    assert_equal 200, status
    assert_equal "set", JSON.parse(body)["credential"]["status"]
    refute_includes body, KEY
    refute_includes call.("/api/credentials")[1], KEY
    # The chat hears of it (it may have asked for it); never the value.
    assert_equal [["credential_set", { "credential" => "tavily", "by" => "Emma" }]], @db.events.map { _1.values_at("kind", "body") }
    assert_equal 204, call.("/api/credentials/tavily", "DELETE")[0]
    assert_equal 404, call.("/api/credentials/tavily", "DELETE")[0]
    assert_equal "revoked", @store.list.first["status"]
    assert_equal %w[credential_set credential_revoked], @db.events.map { _1["kind"] }
    refute_includes JSON.generate(@db.events), KEY
    refute_includes io.string, KEY # the server never logs it
    refute_includes JSON.generate(@db.records), KEY
    assert_equal [%w[credential_requested none], %w[credential_set requested], %w[credential_revoked set]],
                 @db.audit.map { [_1["kind"], _1["detail"]["was"]] }
    assert_equal [nil, "Emma", "Emma"], @db.audit.map { _1["detail"]["by"] }
  end

  # The audit holds what happened to a key and where it went, never its
  # value (nor what the asker wrote of it), and keeps it for good.
  def test_the_audit_never_holds_the_value
    @store.request("tavily", purpose: "for Emma's search at 090-1234-5678")
    @store.set("tavily", KEY, by: "Emma", expires_at: (@now + 3600).iso8601)
    with_http { C::HTTP.new(@store, toolset: "web").request("POST", "https://api.tavily.com/search", json: {}, credential: "tavily", tool: "web_search") }
    @store.request("tavily", again: true)
    @store.decline("tavily", by: "Emma")
    @store.request("tavily")
    @store.set("tavily", KEY.reverse, by: "Emma")
    sealed = @db.credential("tavily")["secret"]
    @store.revoke("tavily", by: "Emma")
    assert_equal %w[credential_requested credential_set credential_used credential_requested credential_declined
                    credential_requested credential_set credential_revoked], @db.audit.map { _1["kind"] }
    stored = @db.audit.map { JSON.generate(_1) }.join
    [KEY, KEY.reverse, sealed, "090-1234-5678", "search at"].each { refute_includes stored, _1 }

    # Appended only.
    file = File.join(@dir, "a.sqlite3")
    db = Mio::DB.new(file)
    Mio::Audit.record(db, "credential_used", { "name" => "x" })
    sql = SQLite3::Database.new(file)
    assert_raises(SQLite3::ConstraintException) { sql.execute("UPDATE audit SET kind = 'x'") }
    assert_raises(SQLite3::ConstraintException) { sql.execute("DELETE FROM audit") }
    assert_equal 1, db.audit.size
    assert_raises(ArgumentError) { Mio::Audit.record(db, "unknown") }
  end

  # The audit cannot be written while the block runs.
  def audit_failing(db)
    db.define_singleton_method(:add_audit) { |**| raise SQLite3::IOException, "disk I/O error" }
    yield
  ensure
    db.singleton_class.send(:remove_method, :add_audit)
  end

  # A change and its audit row are written together, or neither: what
  # cannot be recorded is not done, and a key is not sent.
  def test_what_cannot_be_audited_is_not_done
    db = Mio::DB.new(File.join(@dir, "f.sqlite3"))
    store = C::Store.new(db: db, cipher: C::Cipher.new("k" * 32), slots: [SLOT])
    audit_failing(db) { assert_raises(SQLite3::IOException) { store.request("tavily") } }
    assert_nil db.credential("tavily")
    store.request("tavily")
    audit_failing(db) { assert_raises(SQLite3::IOException) { store.set("tavily", KEY, by: "Emma") } }
    assert_equal "requested", db.credential("tavily")["status"]
    store.set("tavily", KEY, by: "Emma")
    hosts, = with_http do
      audit_failing(db) do
        assert_raises(SQLite3::IOException) do
          C::HTTP.new(store, toolset: "web").request("POST", "https://api.tavily.com/search", json: {}, credential: "tavily", tool: "web_search")
        end
      end
    end
    assert_empty hosts
    assert_nil db.credential("tavily")["last_used_at"]
    audit_failing(db) { assert_raises(SQLite3::IOException) { store.revoke("tavily", by: "Emma") } }
    assert_equal "set", db.credential("tavily")["status"]
    assert_equal %w[credential_requested credential_set], db.audit.map { _1["kind"] }
    assert store.revoke("tavily", by: "Emma")
    assert_equal "set", db.audit.last["detail"]["was"]
  end
end
