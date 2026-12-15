require "webauthn"
require "openssl"
require "securerandom"
require "base64"
require "time"

module Mio
  # Users and their sign-in with passkeys (WebAuthn). Always on:
  # auth.origin is required, and every /api/ call but the token exchange
  # and /api/version needs a bearer token.
  #
  # The passkey ceremony runs in a web page the server serves at
  # auth.origin (/auth/login), not in the app: the relying party ID is the
  # server's own host, so a self-hosted server needs no domain of its own
  # and the app no Associated Domains. The app opens the page with
  # ASWebAuthenticationSession and gets the result back as
  # mio://auth?code=..., then trades the code for a bearer token:
  #
  #   app: verifier (random), app_challenge = base64url(SHA-256(verifier))
  #   app -> /auth/login?app_challenge=...             (page, in the browser sheet)
  #   page -> POST /auth/login/options | /auth/register/options  -> ceremony id, WebAuthn options
  #   page -> navigator.credentials.get | create
  #   page -> POST /auth/login/verify | /auth/register/verify    -> mio://auth?code=...
  #   app -> POST /api/auth/token {code, verifier}                -> token
  #
  # The code is good once, for a short time, and only with the verifier
  # (PKCE): another app that catches the mio:// URL cannot use it.
  #
  # Registering needs an invite. Pending ceremonies and codes live in memory
  # only; a restart drops them. Tokens and invite codes are stored as
  # SHA-256 only.
  class Auth
    class Error < StandardError; end

    CEREMONY_SECONDS = 300
    CODE_SECONDS = 120
    INVITE_HOURS = 24
    # A token not used for this long stops working.
    TOKEN_IDLE_DAYS = 90
    # last_used_at is written at most this often.
    TOUCH_SECONDS = 3600
    MAX_NAME = 20
    MAX_DEVICE = 40
    APP_CHALLENGE = /\A[A-Za-z0-9_-]{43}\z/
    CALLBACK = "mio://auth"
    # Crockford-like: no 0/O, 1/I/L, so a code read aloud is typed right.
    INVITE_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789".chars.freeze

    # Tokens issued without a passkey (issue_token) start with this, so they
    # can be told apart and refused while debugging is off.
    CLIENT_TOKEN_PREFIX = "mioclient_"
    # Client tokens are a back door for debugging (bin/client), not a
    # setting: the server accepts them only while it runs with DEBUG=1.
    DEBUG_ENV = "DEBUG"

    def self.client_tokens?(env = ENV) = env[DEBUG_ENV] == "1"

    # origin: auth.origin (https://host, or http://localhost[:port]); required.
    # client_tokens: the tokens of issue_token are accepted (off by default;
    # DEBUG=1 only).
    def initialize(db:, origin:, clock: -> { Time.now }, client_tokens: false)
      raise ArgumentError, "auth.origin is required" if origin.to_s.empty?
      @db = db
      @client_tokens = client_tokens
      @origin = origin
      @clock = clock
      @pending = {}
      @codes = {}
      @mutex = Mutex.new
      @rp = WebAuthn::RelyingParty.new(allowed_origins: [origin], id: URI.parse(origin).host, name: "Mio")
    end

    attr_reader :origin

    def client_tokens? = @client_tokens

    # The relying party (tests sign with WebAuthn::FakeClient against it).
    attr_reader :rp

    # --- the page's calls ---------------------------------------------------

    # Sign-in with any passkey of this server (discoverable credentials, so
    # no name is asked).
    def login_options(app_challenge:)
      check_app_challenge(app_challenge)
      options = @rp.options_for_authentication(user_verification: "required")
      ceremony = remember("type" => "login", "challenge" => options.challenge, "app_challenge" => app_challenge)
      { "ceremony" => ceremony, "publicKey" => options.as_json }
    end

    def login_verify(ceremony:, credential:)
      p = take(ceremony, "login")
      stored = nil
      cred, = @rp.verify_authentication(credential, p["challenge"], user_verification: true) do |c|
        stored = @db.passkey(c.id) or raise Error, "This passkey is not registered on this server"
        StoredKey.new(stored["public_key"], stored["sign_count"])
      end
      user = @db.user(stored["user_id"]) or raise Error, "The family member for this passkey was not found"
      handle = cred.user_handle
      raise Error, "The passkey does not match the family member" if handle && handle != user["webauthn_id"]
      @db.touch_passkey(stored["id"], sign_count: cred.sign_count.to_i)
      { "redirect" => redirect(user["id"], p["app_challenge"]) }
    rescue WebAuthn::Error => e
      raise Error, "The passkey could not be verified (#{e.class.name.split("::").last})"
    end

    # A new user, with an invite and the name the family will call them.
    # An invite made for a user (invite(for_user:)) adds a passkey to that
    # user instead, and the name is not asked.
    def register_options(app_challenge:, invite:, name:)
      check_app_challenge(app_challenge)
      found = @db.usable_invite(digest(normalize_invite(invite)), at: now_s) or raise Error, "The invite code is wrong or has expired"
      if found["for_user"]
        user = @db.user(found["for_user"]) or raise Error, "The family member for this invite code was not found"
        name = user["name"]
        webauthn_id = user["webauthn_id"]
        exclude = @db.passkeys_of(user["id"]).map { _1["credential_id"] }
      else
        name = check_name(name)
        raise Error, "That name is already taken" if @db.user_named(name)
        webauthn_id = WebAuthn.generate_user_id
        exclude = []
      end
      options = @rp.options_for_registration(
        user: { id: webauthn_id, name: name, display_name: name }, exclude: exclude,
        authenticator_selection: { resident_key: "required", require_resident_key: true, user_verification: "required" }
      )
      ceremony = remember("type" => "register", "challenge" => options.challenge, "app_challenge" => app_challenge,
                          "invite_id" => found["id"], "user_id" => user&.fetch("id"), "name" => name, "webauthn_id" => webauthn_id)
      { "ceremony" => ceremony, "publicKey" => options.as_json }
    end

    def register_verify(ceremony:, credential:)
      p = take(ceremony, "register")
      cred = @rp.verify_registration(credential, p["challenge"], user_verification: true)
      key = { invite_id: p["invite_id"], credential_id: cred.id, public_key: cred.public_key, sign_count: cred.sign_count.to_i }
      if p["user_id"]
        raise Error, "The invite code has already been used" unless @db.add_passkey(user_id: p["user_id"], **key)
        user_id = p["user_id"]
      else
        user = @db.register_user(name: p["name"], webauthn_id: p["webauthn_id"], **key)
        raise Error, "The invite code has already been used, or that name is already taken" unless user
        user_id = user["id"]
      end
      { "redirect" => redirect(user_id, p["app_challenge"]) }
    rescue WebAuthn::Error => e
      raise Error, "The passkey could not be registered (#{e.class.name.split("::").last})"
    end

    # --- the app's calls ----------------------------------------------------

    # The code from mio://auth and the verifier it was asked with -> a
    # bearer token, and the user ({"token", "user" => row}). device: the
    # name the family gave this device (shown in the device list only).
    def exchange(code:, verifier:, device: nil)
      entry = @mutex.synchronize { @codes.delete(digest(code.to_s)) }
      raise Error, "The code is wrong or has expired" unless entry && entry["expires"] > @clock.call
      expected = Base64.urlsafe_encode64(OpenSSL::Digest::SHA256.digest(verifier.to_s), padding: false)
      raise Error, "The code is wrong or has expired" unless secure_equal(expected, entry["app_challenge"])
      token = random_token
      @db.add_auth_token(user_id: entry["user_id"], token_hash: digest(token), device: device_name(device))
      { "token" => token, "user" => @db.user(entry["user_id"]) }
    end

    # A new bearer token of the user, without a passkey, for debugging: only
    # from this Mac (bin/client, with the DB at hand). The server accepts it
    # only while it runs with DEBUG=1.
    def issue_token(user_id, device: nil)
      token = CLIENT_TOKEN_PREFIX + random_token
      @db.add_auth_token(user_id: user_id, token_hash: digest(token), device: device_name(device))
      token
    end

    # The user a bearer token belongs to ({"id", "name"}), or nil.
    def user_for(token)
      return nil if token.to_s.empty?
      return nil if token.start_with?(CLIENT_TOKEN_PREFIX) && !@client_tokens
      row = @db.auth_token(digest(token), since: (@clock.call - TOKEN_IDLE_DAYS * 86_400).iso8601(3)) or return nil
      @db.touch_auth_token(row["id"]) if Time.iso8601(row["last_used_at"]) < @clock.call - TOUCH_SECONDS
      { "id" => row["user_id"], "name" => row["user_name"] }
    end

    def sign_out(token) = @db.delete_auth_token(digest(token.to_s))

    # The user's signed-in devices: [{"id", "device", "created_at",
    # "last_used_at", "current"}]; current: the one asking (its token).
    # last_used_at is written at most every TOUCH_SECONDS, so it is rough.
    def devices(user_id, current_token:)
      current = digest(current_token.to_s)
      @db.auth_tokens_of(user_id, since: (@clock.call - TOKEN_IDLE_DAYS * 86_400).iso8601(3)).map do |t|
        t.slice("id", "device", "created_at", "last_used_at").merge("current" => t["token_hash"] == current)
      end
    end

    # Signs out one of the user's devices; false if it is not theirs.
    def sign_out_device(user_id, id) = @db.delete_auth_token_of(user_id, id)

    # A new invite: {"code" => "ABCDE-FGHJK", "expires_at"}. created_by:
    # users.id, or nil. for_user: users.id to add a passkey to (a new
    # device on another Apple account, or after auth.origin changed); only
    # from bin/mio-user, as it signs in as that user.
    def invite(created_by: nil, for_user: nil)
      raw = Array.new(10) { INVITE_ALPHABET[SecureRandom.random_number(INVITE_ALPHABET.size)] }.join
      expires = (@clock.call + INVITE_HOURS * 3600).iso8601(3)
      @db.add_invite(code_hash: digest(raw), expires_at: expires, created_by: created_by, for_user: for_user)
      { "code" => "#{raw[0, 5]}-#{raw[5, 5]}", "expires_at" => expires }
    end

    # The bearer token of a request, or nil.
    def self.bearer(env)
      env["HTTP_AUTHORIZATION"].to_s[/\ABearer ([A-Za-z0-9_-]+)\z/, 1]
    end

    StoredKey = Struct.new(:public_key, :sign_count)

    private

    def now_s = @clock.call.iso8601(3)

    def check_app_challenge(value)
      raise Error, "Open this from the app" unless value.is_a?(String) && value.match?(APP_CHALLENGE)
    end

    def check_name(name)
      name = name.to_s.unicode_normalize(:nfkc).strip
      raise Error, "Enter a name" if name.empty?
      raise Error, "A name can be at most #{MAX_NAME} characters" if name.length > MAX_NAME
      raise Error, "That name cannot be used" if name.match?(/[[:cntrl:]]/) || name == "local" || name.match?(/\Auser:/i)
      name
    end

    def normalize_invite(code) = code.to_s.upcase.gsub(/[\s-]/, "")

    # Plain text of at most MAX_DEVICE characters, or nil.
    def device_name(value)
      return nil unless value.is_a?(String)
      name = value.unicode_normalize(:nfkc).gsub(/[[:cntrl:]]/, " ").strip.squeeze(" ")[0, MAX_DEVICE]
      name.empty? ? nil : name
    end

    # Keeps a ceremony for CEREMONY_SECONDS; returns its id.
    def remember(data)
      id = random_token
      @mutex.synchronize do
        prune
        @pending[id] = data.merge("expires" => @clock.call + CEREMONY_SECONDS)
      end
      id
    end

    # A ceremony is used once, whatever comes of it.
    def take(id, type)
      p = @mutex.synchronize { @pending.delete(id.to_s) }
      raise Error, "Time ran out. Please try again" unless p && p["type"] == type && p["expires"] > @clock.call
      p
    end

    def redirect(user_id, app_challenge)
      code = random_token
      @mutex.synchronize do
        prune
        @codes[digest(code)] = { "user_id" => user_id, "app_challenge" => app_challenge, "expires" => @clock.call + CODE_SECONDS }
      end
      "#{CALLBACK}?code=#{code}"
    end

    def prune
      t = @clock.call
      @pending.delete_if { _2["expires"] <= t }
      @codes.delete_if { _2["expires"] <= t }
    end

    def random_token = SecureRandom.urlsafe_base64(32)

    def digest(s) = OpenSSL::Digest::SHA256.hexdigest(s)

    def secure_equal(a, b) = a.bytesize == b.to_s.bytesize && OpenSSL.fixed_length_secure_compare(a, b.to_s)
  end
end
