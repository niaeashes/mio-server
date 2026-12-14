require_relative "test_helper"
require "rack/mock"
require "webauthn/fake_client"

class AuthTest < Minitest::Test
  include TestHelpers

  def setup
    @now = Time.now
    @db = Mio::DB.new(":memory:")
    @auth = Mio::Auth.new(db: @db, origin: ORIGIN, clock: -> { @now })
    worker = Struct.new(:x) { def wake; end; def publish_status; end }.new
    @app = Mio::App.new(db: @db, hub: Mio::Hub.new, worker: worker, persona: persona, auth: @auth)
    @client = WebAuthn::FakeClient.new(ORIGIN)
  end

  # What the app makes before opening the page.
  def pkce
    verifier = SecureRandom.urlsafe_base64(32)
    [verifier, Base64.urlsafe_encode64(OpenSSL::Digest::SHA256.digest(verifier), padding: false)]
  end

  def call(method, path, body: nil, origin: ORIGIN, token: nil)
    headers = { method: method }
    headers[:input] = JSON.generate(body) if body
    headers["HTTP_ORIGIN"] = origin if origin
    headers["HTTP_AUTHORIZATION"] = "Bearer #{token}" if token
    status, h, res = @app.call(Rack::MockRequest.env_for(path, headers))
    text = res.join
    [status, (h["content-type"].to_s.include?("json") ? JSON.parse(text) : text), h]
  end

  def code_from(redirect)
    assert_match %r{\Amio://auth\?code=[A-Za-z0-9_-]+\z}, redirect
    redirect.split("code=").last
  end

  # Registers through the page's calls; returns [token, me].
  def register(name, invite: @auth.invite["code"], client: @client, device: nil)
    verifier, challenge = pkce
    s, o = call("POST", "/auth/register/options", body: { app_challenge: challenge, invite: invite, name: name })
    assert_equal 200, s, o.inspect
    assert_equal "required", o["publicKey"]["authenticatorSelection"]["residentKey"]
    cred = client.create(challenge: o["publicKey"]["challenge"], user_verified: true)
    s, r = call("POST", "/auth/register/verify", body: { ceremony: o["ceremony"], credential: cred })
    assert_equal 200, s, r.inspect
    s, t = call("POST", "/api/auth/token", body: { code: code_from(r["redirect"]), verifier: verifier, device: device }, origin: nil)
    assert_equal 200, s, t.inspect
    [t["token"], t["me"]]
  end

  def sign_in(user, client: @client, rp_id: nil, device: nil)
    verifier, challenge = pkce
    s, o = call("POST", "/auth/login/options", body: { app_challenge: challenge })
    assert_equal 200, s
    handle = Base64.urlsafe_decode64(user["webauthn_id"])
    cred = client.get(challenge: o["publicKey"]["challenge"], user_verified: true, user_handle: handle, rp_id: rp_id)
    s, r = call("POST", "/auth/login/verify", body: { ceremony: o["ceremony"], credential: cred })
    return [s, r] unless s == 200
    call("POST", "/api/auth/token", body: { code: code_from(r["redirect"]), verifier: verifier, device: device }, origin: nil)
  end

  def test_page_is_served_with_a_strict_policy
    s, html, h = call("GET", "/auth/login", origin: nil)
    assert_equal 200, s
    assert_includes html, "/auth/login.js"
    assert_includes h["content-security-policy"], "script-src 'self'"
    assert_equal "no-store", h["cache-control"]
    s, js, = call("GET", "/auth/login.js", origin: nil)
    assert_equal 200, s
    assert_includes js, "navigator.credentials.create"
    assert_equal 404, call("GET", "/auth/../app.rb", origin: nil)[0]
  end

  def test_register_sign_in_and_speak_as_the_user
    token, me = register("Emma")
    user = @db.user_named("Emma")
    assert_equal({ "login" => "user:#{user["id"]}", "name" => "Emma", "user_id" => user["id"] }, me)

    s, session = call("GET", "/api/session", token: token, origin: nil)
    assert_equal 200, s
    assert_equal "passkey", session["auth"]
    assert_equal "Emma", session["me"]["name"]

    s, posted = call("POST", "/api/messages", body: { content: "Hello" }, token: token, origin: nil)
    assert_equal 201, s
    assert_equal ["user:#{user["id"]}", "Emma", user["id"]], posted["message"].values_at("speaker", "speaker_name", "user_id")
    # The name is a private term; the "user:N" login is not a name.
    assert_includes @db.speaker_names, "Emma"
    refute @db.speaker_names.any? { _1.start_with?("user:") }

    # The same passkey signs in again, as the same user.
    s, t = sign_in(user)
    assert_equal 200, s, t.inspect
    assert_equal "Emma", t["me"]["name"]
    refute_equal token, t["token"]
  end

  def test_api_needs_a_token
    assert_equal 401, call("GET", "/api/session", origin: nil)[0]
    assert_equal 401, call("GET", "/api/messages", token: "nope", origin: nil)[0]
    assert_equal 401, call("GET", "/api/events", origin: nil)[0]
    assert_equal 401, call("POST", "/api/invites", origin: nil)[0]
    s, = call("POST", "/api/messages", body: { content: "x" }, token: "nope", origin: nil)
    assert_equal 401, s
    assert_equal 0, @db.messages.size
  end

  def test_code_needs_its_verifier_and_is_used_once
    verifier, challenge = pkce
    s, o = call("POST", "/auth/register/options", body: { app_challenge: challenge, invite: @auth.invite["code"], name: "Emma" })
    assert_equal 200, s
    cred = @client.create(challenge: o["publicKey"]["challenge"], user_verified: true)
    _, r = call("POST", "/auth/register/verify", body: { ceremony: o["ceremony"], credential: cred })
    code = code_from(r["redirect"])
    # Someone who caught the URL but has no verifier: refused, and the code is gone.
    s, = call("POST", "/api/auth/token", body: { code: code, verifier: pkce[0] }, origin: nil)
    assert_equal 400, s
    s, = call("POST", "/api/auth/token", body: { code: code, verifier: verifier }, origin: nil)
    assert_equal 400, s
  end

  def test_code_expires
    verifier, challenge = pkce
    _, o = call("POST", "/auth/register/options", body: { app_challenge: challenge, invite: @auth.invite["code"], name: "Emma" })
    cred = @client.create(challenge: o["publicKey"]["challenge"], user_verified: true)
    _, r = call("POST", "/auth/register/verify", body: { ceremony: o["ceremony"], credential: cred })
    @now += Mio::Auth::CODE_SECONDS + 1
    s, = call("POST", "/api/auth/token", body: { code: code_from(r["redirect"]), verifier: verifier }, origin: nil)
    assert_equal 400, s
  end

  def test_invites_are_one_use_and_expire
    invite = @auth.invite["code"]
    assert_match(/\A[A-Z2-9]{5}-[A-Z2-9]{5}\z/, invite)
    register("Emma", invite: invite)
    _, challenge = pkce
    s, r = call("POST", "/auth/register/options", body: { app_challenge: challenge, invite: invite, name: "Other" })
    assert_equal 400, s
    assert_match(/invite code/, r["error"])

    late = @auth.invite["code"]
    @now += Mio::Auth::INVITE_HOURS * 3600 + 1
    s, = call("POST", "/auth/register/options", body: { app_challenge: challenge, invite: late, name: "Other" })
    assert_equal 400, s

    # Typed in lower case, without the dash: still the code.
    fresh = @auth.invite["code"]
    s, = call("POST", "/auth/register/options", body: { app_challenge: challenge, invite: fresh.downcase.delete("-"), name: "Other" })
    assert_equal 200, s
  end

  def test_names_must_be_free_and_plain
    register("Emma")
    _, challenge = pkce
    [["Emma", /already taken/], ["", /Enter a name/], ["a" * 21, /20 characters/], ["user:3", /cannot be used/], ["local", /cannot be used/]].each do |name, error|
      s, r = call("POST", "/auth/register/options", body: { app_challenge: challenge, invite: @auth.invite["code"], name: name })
      assert_equal 400, s, name
      assert_match error, r["error"], name
    end
  end

  def test_page_calls_must_come_from_the_page
    _, challenge = pkce
    s, = call("POST", "/auth/login/options", body: { app_challenge: challenge }, origin: "https://evil.example")
    assert_equal 403, s
    s, = call("POST", "/auth/login/options", body: { app_challenge: challenge }, origin: nil)
    assert_equal 403, s
    # Not opened from the app (no app_challenge).
    s, r = call("POST", "/auth/login/options", body: {})
    assert_equal 400, s
    assert_match(/from the app/, r["error"])
  end

  def test_passkey_for_another_site_or_unknown_is_refused
    token, = register("Emma")
    refute_nil token
    user = @db.user_named("Emma")
    # A passkey this server never registered.
    stranger = WebAuthn::FakeClient.new(ORIGIN)
    stranger.create(user_verified: true)
    s, r = sign_in(user, client: stranger)
    assert_equal 400, s
    assert_match(/not registered/, r["error"])
    # The right passkey, but the page was not this server's: the gem refuses it.
    elsewhere = WebAuthn::FakeClient.new("https://evil.example", authenticator: @client.send(:authenticator))
    s, = sign_in(user, client: elsewhere, rp_id: URI.parse(ORIGIN).host)
    assert_equal 400, s
    assert_equal 200, sign_in(user)[0]
  end

  def test_ceremony_is_used_once
    _, challenge = pkce
    _, o = call("POST", "/auth/register/options", body: { app_challenge: challenge, invite: @auth.invite["code"], name: "Emma" })
    cred = @client.create(challenge: o["publicKey"]["challenge"], user_verified: true)
    assert_equal 200, call("POST", "/auth/register/verify", body: { ceremony: o["ceremony"], credential: cred })[0]
    s, r = call("POST", "/auth/register/verify", body: { ceremony: o["ceremony"], credential: cred })
    assert_equal 400, s
    assert_match(/try again/, r["error"])
  end

  def test_user_verification_is_required
    _, challenge = pkce
    _, o = call("POST", "/auth/register/options", body: { app_challenge: challenge, invite: @auth.invite["code"], name: "Emma" })
    cred = @client.create(challenge: o["publicKey"]["challenge"], user_verified: false)
    assert_equal 400, call("POST", "/auth/register/verify", body: { ceremony: o["ceremony"], credential: cred })[0]
    assert_nil @db.user_named("Emma")
  end

  def test_sign_out_invites_and_idle_tokens
    token, = register("Emma")
    s, invite = call("POST", "/api/invites", token: token, origin: nil)
    assert_equal 201, s
    other_token, = register("Liam", invite: invite["code"], client: WebAuthn::FakeClient.new(ORIGIN))
    assert_equal "Liam", call("GET", "/api/session", token: other_token, origin: nil)[1]["me"]["name"]

    assert_equal 204, call("DELETE", "/api/auth/token", token: other_token, origin: nil)[0]
    assert_equal 401, call("GET", "/api/session", token: other_token, origin: nil)[0]
    assert_equal 200, call("GET", "/api/session", token: token, origin: nil)[0]

    @now += Mio::Auth::TOKEN_IDLE_DAYS * 86_400 + 60
    assert_equal 401, call("GET", "/api/session", token: token, origin: nil)[0]
  end

  def test_invite_for_a_user_adds_a_passkey
    register("Emma")
    user = @db.user_named("Emma")
    other_device = WebAuthn::FakeClient.new(ORIGIN)
    token, me = register("", invite: @auth.invite(for_user: user["id"])["code"], client: other_device)
    assert_equal user["id"], me["user_id"]
    assert_equal 2, @db.passkeys_of(user["id"]).size
    assert_equal 1, @db.users.size
    assert_equal "Emma", call("GET", "/api/session", token: token, origin: nil)[1]["me"]["name"]
    s, t = sign_in(user, client: other_device)
    assert_equal 200, s
    assert_equal user["id"], t["me"]["user_id"]
  end

  def test_signed_in_devices_are_named_and_can_be_signed_out
    phone, = register("Emma", device: "  Emma's iPhone\n")
    user = @db.user_named("Emma")
    @now += 7200
    # Full-width "Ｍａｃ" stays: device names are NFKC-normalized.
    _, t = sign_in(user, device: "Ｍａｃ" + "x" * 60)
    mac = t["token"]

    s, r = call("GET", "/api/auth/devices", token: mac, origin: nil)
    assert_equal 200, s
    devices = r["devices"]
    # Most recently used first; the asking one is marked; names are cleaned and cut.
    assert_equal ["Mac" + "x" * 37, "Emma's iPhone"], devices.map { _1["device"] }
    assert_equal [true, false], devices.map { _1["current"] }
    refute devices.any? { _1.key?("token_hash") }

    # Another family member cannot see or sign out these.
    other, = register("Liam", client: WebAuthn::FakeClient.new(ORIGIN))
    assert_equal 1, call("GET", "/api/auth/devices", token: other, origin: nil)[1]["devices"].size
    assert_equal 404, call("DELETE", "/api/auth/devices/#{devices[1]["id"]}", token: other, origin: nil)[0]
    assert_equal 200, call("GET", "/api/session", token: phone, origin: nil)[0]

    # The Mac signs the iPhone out.
    assert_equal 204, call("DELETE", "/api/auth/devices/#{devices[1]["id"]}", token: mac, origin: nil)[0]
    assert_equal 401, call("GET", "/api/session", token: phone, origin: nil)[0]
    assert_equal ["Mac" + "x" * 37], call("GET", "/api/auth/devices", token: mac, origin: nil)[1]["devices"].map { _1["device"] }

    # No name given: none kept.
    _, t = sign_in(user)
    assert_includes call("GET", "/api/auth/devices", token: t["token"], origin: nil)[1]["devices"].map { _1["device"] }, nil
    assert_equal 401, call("GET", "/api/auth/devices", origin: nil)[0]
  end

  def test_tokens_from_before_device_names_are_kept
    Dir.mktmpdir do |dir|
      path = File.join(dir, "mio.sqlite3")
      old = SQLite3::Database.new(path)
      old.execute("CREATE TABLE auth_tokens (id INTEGER PRIMARY KEY AUTOINCREMENT, user_id INTEGER NOT NULL, " \
                  "token_hash TEXT NOT NULL UNIQUE, created_at TEXT NOT NULL, last_used_at TEXT NOT NULL)")
      old.execute("INSERT INTO auth_tokens (user_id, token_hash, created_at, last_used_at) VALUES (1, 'h', '2026-12-14', '2026-12-14')")
      old.close
      db = Mio::DB.new(path)
      rows = db.auth_tokens_of(1, since: "2026-01-01")
      assert_equal [["h", nil]], rows.map { _1.values_at("token_hash", "device") }
    end
  end

  # The app asks this before signing in, to say which side to update.
  def test_version_needs_no_sign_in
    s, v, h = call("GET", "/api/version", origin: nil)
    assert_equal 200, s
    assert_equal({ "api" => Mio::App::API_VERSION, "min_app_api" => Mio::App::MIN_APP_API }, v)
    assert_operator v["min_app_api"], :<=, v["api"]
    assert_equal "no-store", h["cache-control"]
    assert_equal 401, call("POST", "/api/version", origin: nil)[0]
  end

  def test_tokens_are_stored_hashed
    token, = register("Emma")
    refute @db.instance_variable_get(:@db).execute("SELECT token_hash FROM auth_tokens").any? { _1["token_hash"] == token }
  end

  # Sign-in is required: no Auth without an origin, no App without an Auth,
  # and the Tailscale-User-* headers make no one a speaker.
  def test_sign_in_is_required
    [nil, ""].each { |origin| assert_raises(ArgumentError) { Mio::Auth.new(db: @db, origin: origin) } }
    assert_raises(ArgumentError) { Mio::App.new(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona) }
    tailscale = { "HTTP_TAILSCALE_USER_LOGIN" => "a@b", "HTTP_TAILSCALE_USER_NAME" => "a" }
    assert_equal 401, @app.call(Rack::MockRequest.env_for("/api/session", tailscale))[0]
    posted = Rack::MockRequest.env_for("/api/messages", tailscale.merge(method: "POST", input: JSON.generate(content: "x")))
    assert_equal 401, @app.call(posted)[0]
    assert_equal 0, @db.messages.size
  end

  def test_link_old_messages_to_a_user
    @db.add_message(role: "user", content: "An earlier message", speaker: "emma@example.com", speaker_name: "Emma")
    register("Emma")
    user = @db.user_named("Emma")
    assert_equal 1, @db.link_speaker("emma@example.com", user["id"])
    assert_equal user["id"], @db.messages.first["user_id"]
    assert_equal 0, @db.link_speaker("emma@example.com", user["id"])
  end
end
