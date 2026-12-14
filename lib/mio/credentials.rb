require "openssl"
require "base64"
require "fileutils"
require "json"
require "net/http"
require "securerandom"
require "time"
require "uri"

module Mio
  # Secrets that toolsets use, entered by the family in the app and never
  # seen by a model.
  #
  # - What a credential is for is fixed in code: a toolset declares a Slot
  #   (name, how it is used, where it may go). Mio can only ask for a
  #   declared slot (request_credential), which puts a form in the chat; a
  #   family member enters the value there and it goes straight to the
  #   server (PUT /api/credentials/<name>), never through a message.
  # - Write only: nothing returns the value. The only use is a header on an
  #   https request to the slot's origin, made by HTTP below, for the
  #   toolset the slot belongs to. No body, query, URL or environment.
  # - A different use or origin is a different slot: a set value is never
  #   re-pointed. The use is bound into the encryption, so editing it in
  #   the DB makes the value unreadable.
  # - Every use is recorded; values are masked in log lines and in what the
  #   requests return.
  # - At rest: AES-256-GCM, with a key from the environment
  #   (MIO_CREDENTIALS_KEY, base64 of 32 bytes) or a key file (made, mode
  #   0600, when missing). This protects a copied DB or backup, not a taken
  #   server.
  module Credentials
    class Error < StandardError; end

    USES = %w[http_header].freeze
    SCHEMES = ["Bearer", "Basic", nil].freeze
    MAX_VALUE_CHARS = 4096
    # Values shorter than this are not masked (they would mask ordinary text).
    MIN_MASK_CHARS = 8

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
    # / set / revoked (the value erased).
    class Store
      def initialize(db:, cipher:, slots:, logger: nil, clock: -> { Time.now })
        @db = db
        @cipher = cipher
        @slots = slots.to_h { [_1.name, _1] }
        @logger = logger
        @clock = clock
        @masks = nil
        @mutex = Mutex.new
      end

      def slot(name) = @slots[name]
      def slots = @slots.values

      # Asks the family for a declared slot. Returns the row; nil for an
      # unknown name. A set one stays as it is (ask again after revoking).
      def request(name, requested_by: nil)
        s = @slots[name] or return nil
        row = @db.credential(name)
        return row if row && %w[requested set].include?(row["status"]) && row_spec(row) == s.spec
        @db.request_credential(name: name, spec: s.spec, purpose: s.purpose, requested_by: requested_by)
      end

      # The family's value (the app). expires_at: ISO8601 or nil.
      def set(name, value, by:, expires_at: nil)
        s = @slots[name] or raise Error, "no credential named #{name}"
        row = @db.credential(name)
        raise Error, "#{name} has not been asked for" unless row && %w[requested set].include?(row["status"])
        raise Error, "#{name} was asked for another use; ask again" unless row_spec(row) == s.spec
        value = value.to_s.strip
        raise Error, "the value is empty" if value.empty?
        raise Error, "the value is too long" if value.length > MAX_VALUE_CHARS
        raise Error, "the value cannot hold line breaks or control characters" if value.match?(/[[:cntrl:]]/)
        expires_at = expires_at && Time.iso8601(expires_at.to_s).iso8601
        @db.set_credential(name, secret: @cipher.encrypt(value, aad(row)), set_by: by, expires_at: expires_at)
        @mutex.synchronize { @masks = nil }
        @db.credential(name)
      rescue ArgumentError
        raise Error, "expires_at must be an ISO8601 time"
      end

      def revoke(name)
        ok = @db.revoke_credential(name)
        @mutex.synchronize { @masks = nil }
        ok
      end

      # What may be shown: no value, ever.
      def list
        rows = @db.credentials.to_h { [_1["name"], _1] }
        @slots.values.map do |s|
          r = rows[s.name] || {}
          { "name" => s.name, "toolset" => s.toolset, "purpose" => s.purpose, "origin" => s.origin, "header" => s.header,
            "scheme" => s.scheme, "status" => status(r), "requested_by" => r["requested_by"], "requested_at" => r["requested_at"],
            "set_by" => r["set_by"], "set_at" => r["set_at"], "expires_at" => r["expires_at"], "last_used_at" => r["last_used_at"] }
        end
      end

      # none / requested / set / expired / revoked
      def status(row)
        return "none" if row.nil? || row.empty?
        return "expired" if row["status"] == "set" && row["expires_at"] && Time.iso8601(row["expires_at"]) <= @clock.call
        row["status"]
      end

      def usable?(name) = status(@db.credential(name)) == "set"

      # [header, value] for a request to url by toolset's tool; raises when
      # it may not be used there. Records the use. For HTTP only.
      def header_for(name, url:, toolset:, tool:)
        s = @slots[name] or raise Error, "no credential named #{name}"
        raise Error, "#{name} belongs to #{s.toolset}, not #{toolset}" unless s.toolset == toolset
        raise Error, "#{name} may only go to #{s.origin}" unless Credentials.origin(url) == s.origin
        row = @db.credential(name)
        raise Error, "#{name} is #{status(row)}" unless status(row) == "set"
        raise Error, "#{name} was asked for another use; ask again" unless row_spec(row) == s.spec
        value = @cipher.decrypt(row["secret"], aad(row)) or raise Error, "#{name} cannot be read (another key?)"
        @db.add_credential_use(name: name, toolset: toolset, tool: tool, origin: s.origin, job_id: Inferences.context[:job_id])
        [s.header, s.scheme ? "#{s.scheme} #{value}" : value]
      end

      # The text with every set value replaced by [credential:<name>].
      def mask(text)
        return text unless text.is_a?(String)
        masks.reduce(text) { |t, (name, v)| t.include?(v) ? t.gsub(v, "[credential:#{name}]") : t }
      end

      private

      def masks
        @mutex.synchronize do
          @masks ||= @db.credentials.filter_map do |r|
            next unless r["secret"]
            v = @cipher.decrypt(r["secret"], aad(r))
            [r["name"], v] if v && v.length >= MIN_MASK_CHARS
          end
        end
      end

      def row_spec(row) = JSON.parse(row["spec"])

      def aad(row) = "#{row["name"]}\n#{row["spec"]}"
    end

    # The one place a credential is put on the wire: JSON over https to the
    # slot's origin, redirects not followed, the reply masked.
    class HTTP
      def initialize(store, toolset:)
        @store = store
        @toolset = toolset
      end

      # => [status code, body (masked)]
      def post_json(url, body, credential:, tool:, timeout: 60)
        uri = URI(url)
        name, value = @store.header_for(credential, url: url, toolset: @toolset, tool: tool)
        req = Net::HTTP::Post.new(uri, "Content-Type" => "application/json", name => value)
        req.body = JSON.generate(body)
        res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: timeout) { _1.request(req) }
        [res.code.to_i, @store.mask(res.body.to_s)]
      rescue Error
        raise
      rescue StandardError => e
        raise Error, @store.mask("#{e.class}: #{e.message}")
      end
    end
  end
end
