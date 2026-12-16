require "openssl"
require "base64"
require "fileutils"
require "json"
require "net/http"
require "securerandom"
require "time"
require "uri"

module Mio
  # Secrets that toolsets use, entered by the user in the app and never
  # seen by a model.
  #
  # - What a credential is for is fixed in code: a toolset declares a Slot
  #   (name, how it is used, where it may go). Mio can only ask for a
  #   declared slot (request_credential), which the chat tells the user of;
  #   a user enters the value in the app and it goes straight to the
  #   server (PUT /api/credentials/<name>), never through a message.
  # - Write only: nothing returns the value. The only use is a header on an
  #   https request to the slot's origin, made by HTTP below, for the
  #   toolset the slot belongs to. No body, query, URL or environment.
  # - A different use or origin is a different slot: a set value is never
  #   re-pointed. The use is bound into the encryption, so editing it in
  #   the DB makes the value unreadable.
  # - Every use, and every change of its state, is recorded in the audit
  #   (Audit), without the value.
  # - At rest: AES-256-GCM, with a key from the environment
  #   (MIO_CREDENTIALS_KEY, base64 of 32 bytes) or a key file (made, mode
  #   0600, when missing). This protects a copied DB or backup, not a taken
  #   server.
  module Credentials
    class Error < StandardError; end

    USES = %w[http_header].freeze
    SCHEMES = ["Bearer", "Basic", nil].freeze
    MAX_VALUE_CHARS = 4096

    # What a toolset needs. origin: "https://host[:port]", matched exactly.
    Slot = Data.define(:name, :toolset, :purpose, :use, :header, :scheme, :origin) do
      def initialize(name:, toolset:, purpose:, origin:, use: "http_header", header: "Authorization", scheme: "Bearer")
        raise ArgumentError, "use: #{use}" unless USES.include?(use)
        raise ArgumentError, "scheme: #{scheme}" unless SCHEMES.include?(scheme)
        raise ArgumentError, "header: #{header}" unless header.match?(/\A[A-Za-z0-9-]+\z/)
        raise ArgumentError, "origin: #{origin}" unless Credentials.origin(origin) == origin
        super
      end

      def spec = { "use" => use, "header" => header, "scheme" => scheme, "origin" => origin, "toolset" => toolset }
    end

    # "https://host[:port]" of an https URL, or nil.
    def self.origin(url)
      u = URI.parse(url.to_s)
      return nil unless u.scheme == "https" && u.host && !u.host.empty? && u.userinfo.nil?
      "https://#{u.host.downcase}#{u.port == 443 ? "" : ":#{u.port}"}"
    rescue URI::InvalidURIError
      nil
    end

    class Cipher
      # key: 32 bytes.
      def initialize(key)
        raise Error, "the credentials key must be 32 bytes" unless key.bytesize == 32
        @key = key
      end

      # From MIO_CREDENTIALS_KEY, else the key file (made when missing).
      def self.load(env:, path:, logger: nil)
        if (b64 = env["MIO_CREDENTIALS_KEY"].to_s.strip) != ""
          return new(Base64.strict_decode64(b64))
        end
        unless File.exist?(path)
          FileUtils.mkdir_p(File.dirname(path))
          File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { _1.write(Base64.strict_encode64(SecureRandom.bytes(32))) }
          logger&.info("credentials: made a new key file #{path}")
        end
        logger&.warn("credentials: #{path} can be read by others; chmod 600 it") if File.stat(path).mode & 0o077 != 0
        new(Base64.strict_decode64(File.read(path).strip))
      rescue ArgumentError
        raise Error, "the credentials key is not base64 of 32 bytes"
      end

      # aad: what the value is bound to (its slot's use).
      def encrypt(plain, aad)
        c = OpenSSL::Cipher.new("aes-256-gcm").encrypt
        c.key = @key
        iv = c.random_iv
        c.auth_data = aad
        ct = c.update(plain) + c.final
        Base64.strict_encode64(iv + c.auth_tag + ct)
      end

      # nil when it cannot be read (another key, or the use was changed).
      def decrypt(blob, aad)
        raw = Base64.strict_decode64(blob)
        c = OpenSSL::Cipher.new("aes-256-gcm").decrypt
        c.key = @key
        c.iv = raw[0, 12]
        c.auth_tag = raw[12, 16]
        c.auth_data = aad
        (c.update(raw[28..]) + c.final).force_encoding("UTF-8")
      rescue OpenSSL::Cipher::CipherError, ArgumentError
        nil
      end
    end

    # The credentials table. States: requested (a slot waiting for a value)
    # / set / revoked (the value erased) / declined (the user chose not to
    # enter one; asking again starts it over).
    class Store
      def initialize(db:, cipher:, slots:, logger: nil, clock: -> { Time.now })
        @db = db
        @cipher = cipher
        @slots = slots
        @logger = logger
        @clock = clock
      end

      # slots: [Slot], or a callable giving them (toolsets approved later).
      def slot_map = (@slots.respond_to?(:call) ? @slots.call : @slots).to_h { [_1.name, _1] }
      def slot(name) = slot_map[name]
      def slots = slot_map.values

      # Asks the user for a declared slot. purpose: what it is for and how
      # to get one, as the asker put it (default: the slot's). Returns the
      # row; nil for an unknown name. A set one stays as it is (ask again
      # after revoking), unless again: it did not work, so its value is
      # erased and a new one asked for.
      def request(name, purpose: nil, again: false)
        s = slot(name) or return nil
        keep = again ? %w[requested] : %w[requested set]
        @db.atomically do
          row = @db.credential(name)
          next row if row && keep.include?(row["status"]) && row_spec(row) == s.spec
          asked = @db.request_credential(name: name, spec: s.spec, purpose: purpose || s.purpose)
          # Not the purpose: the asker wrote it.
          Audit.record(@db, "credential_requested", { "name" => name, "toolset" => s.toolset, "origin" => s.origin,
                                                      "again" => again, "was" => status(row) })
          asked
        end
      end

      # The user's value (the app). expires_at: ISO8601 or nil.
      def set(name, value, by:, expires_at: nil)
        s = slot(name) or raise Error, "no credential named #{name}"
        value = value.to_s.strip
        raise Error, "the value is empty" if value.empty?
        raise Error, "the value is too long" if value.length > MAX_VALUE_CHARS
        raise Error, "the value cannot hold line breaks or control characters" if value.match?(/[[:cntrl:]]/)
        begin
          expires_at = expires_at && Time.iso8601(expires_at.to_s).iso8601
        rescue ArgumentError
          raise Error, "expires_at must be an ISO8601 time"
        end
        @db.atomically do
          row = @db.credential(name)
          raise Error, "#{name} has not been asked for" unless row && %w[requested set].include?(row["status"])
          raise Error, "#{name} was asked for another use; ask again" unless row_spec(row) == s.spec
          @db.set_credential(name, secret: @cipher.encrypt(value, aad(row)), set_by: by, expires_at: expires_at)
          Audit.record(@db, "credential_set", { "name" => name, "toolset" => s.toolset, "origin" => s.origin, "by" => by,
                                                "expires_at" => expires_at, "was" => status(row) })
          @db.credential(name)
        end
      end

      # Erases the value. by: who did (a user's name). False when there was
      # nothing to revoke.
      def revoke(name, by: nil)
        @db.atomically do
          was = status(@db.credential(name))
          next false unless @db.revoke_credential(name)
          Audit.record(@db, "credential_revoked", { "name" => name, "by" => by, "was" => was })
          true
        end
      end

      # The user will not enter the one asked for. False when it was not
      # waiting for a value.
      def decline(name, by: nil)
        @db.atomically do
          next false unless @db.decline_credential(name)
          Audit.record(@db, "credential_declined", { "name" => name, "by" => by })
          true
        end
      end

      # What may be shown: no value, ever.
      def list
        rows = @db.credentials.to_h { [_1["name"], _1] }
        slots.map do |s|
          r = rows[s.name] || {}
          { "name" => s.name, "toolset" => s.toolset, "purpose" => r["purpose"] || s.purpose, "origin" => s.origin, "header" => s.header,
            "scheme" => s.scheme, "status" => status(r), "requested_at" => r["requested_at"],
            "set_by" => r["set_by"], "set_at" => r["set_at"], "expires_at" => r["expires_at"], "last_used_at" => r["last_used_at"] }
        end
      end

      # none / requested / set / expired / revoked / declined
      def status(row)
        return "none" if row.nil? || row.empty?
        return "expired" if row["status"] == "set" && row["expires_at"] && Time.iso8601(row["expires_at"]) <= @clock.call
        row["status"]
      end

      def usable?(name) = status(@db.credential(name)) == "set"

      # [header, value] for a request to url by toolset's tool; raises when
      # it may not be used there. Records the use, before it is made: when
      # it cannot be recorded, it is not made.
      def header_for(name, url:, toolset:, tool:)
        s = slot(name) or raise Error, "no credential named #{name}"
        raise Error, "#{name} belongs to #{s.toolset}, not #{toolset}" unless s.toolset == toolset
        raise Error, "#{name} may only go to #{s.origin}" unless Credentials.origin(url) == s.origin
        row = @db.credential(name)
        raise Error, "#{name} is #{status(row)}" unless status(row) == "set"
        raise Error, "#{name} was asked for another use; ask again" unless row_spec(row) == s.spec
        value = @cipher.decrypt(row["secret"], aad(row)) or raise Error, "#{name} cannot be read (another key?)"
        @db.atomically do
          @db.touch_credential(name)
          Audit.record(@db, "credential_used", { "name" => name, "toolset" => toolset, "tool" => tool, "origin" => s.origin })
        end
        [s.header, s.scheme ? "#{s.scheme} #{value}" : value]
      end

      private

      def row_spec(row) = JSON.parse(row["spec"])

      def aad(row) = "#{row["name"]}\n#{row["spec"]}"
    end

    # The one place a credential is put on the wire: a request over https to
    # the slot's origin, redirects not followed.
    class HTTP
      # What came back. headers: {lowercase name => value}.
      Response = Data.define(:code, :body, :headers)

      def initialize(store, toolset:)
        @store = store
        @toolset = toolset
      end

      # => [status code, body]. json: the body, sent as JSON (nil: none).
      def request(method, url, credential:, tool:, json: nil, timeout: 60)
        r = exchange(method, url, credential: credential, tool: tool, json: json, timeout: timeout)
        [r.code, r.body]
      end

      # => Response. headers: more to send (never the credential's).
      def exchange(method, url, credential:, tool:, json: nil, headers: {}, timeout: 60)
        name, value = @store.header_for(credential, url: url, toolset: @toolset, tool: tool)
        self.class.exchange(method, url, json: json, headers: headers.merge(name => value), timeout: timeout)
      end

      # Without a credential: [status code, body].
      def self.plain(method, url, json: nil, headers: {}, timeout: 60)
        r = exchange(method, url, json: json, headers: headers, timeout: timeout)
        [r.code, r.body]
      end

      # Without a credential: a Response.
      def self.exchange(method, url, json: nil, headers: {}, timeout: 60)
        uri = URI(url)
        raise Error, "only https: #{url}" unless uri.scheme == "https"
        req = Net::HTTP.const_get(method.to_s.capitalize).new(uri, { "Accept" => "application/json" }.merge(headers))
        if json
          req["Content-Type"] = "application/json"
          req.body = JSON.generate(json)
        end
        res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: timeout) { _1.request(req) }
        got = res.respond_to?(:each_header) ? res.each_header.to_h { |k, v| [k.downcase, v] } : {}
        Response.new(code: res.code.to_i, body: res.body.to_s, headers: got)
      end
    end
  end
end
