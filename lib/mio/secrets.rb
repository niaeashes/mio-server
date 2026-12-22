require "openssl"
require "base64"
require "fileutils"
require "json"
require "securerandom"

module Mio
  # Values the users give that only the code that uses them may read: never
  # sent to a model, never logged, never given back by the API, and kept
  # out of the record (Records: hidden_from_models is no place for them).
  #
  # - One per name: the value there is now, or none. Giving one again puts
  #   it in place of the one before; removing it leaves none. What became
  #   of it is not kept here (Audit keeps what its user records).
  # - Each is bound to what it may be used for (spec: a JSON object its
  #   user fixes, such as a credential's slot). The spec is bound into the
  #   encryption, so editing it in the DB makes the value unreadable, never
  #   re-pointed.
  # - That a value was entered is nothing by itself: what asked for it
  #   learns of it from the users (request_credential: the chat gives the
  #   task their answer), and then reads whether it is there.
  # - At rest: AES-256-GCM, with a key from the environment
  #   (MIO_CREDENTIALS_KEY, base64 of 32 bytes) or a key file (made, mode
  #   0600, when missing). This protects a copied DB or backup, not a taken
  #   server.
  module Secrets
    class Error < StandardError; end

    class Cipher
      # key: 32 bytes.
      def initialize(key)
        raise Error, "the secrets key must be 32 bytes" unless key.bytesize == 32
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
          logger&.info("secrets: made a new key file #{path}")
        end
        logger&.warn("secrets: #{path} can be read by others; chmod 600 it") if File.stat(path).mode & 0o077 != 0
        new(Base64.strict_decode64(File.read(path).strip))
      rescue ArgumentError
        raise Error, "the secrets key is not base64 of 32 bytes"
      end

      # aad: what the value is bound to (its name and spec).
      def encrypt(plain, aad)
        c = OpenSSL::Cipher.new("aes-256-gcm").encrypt
        c.key = @key
        iv = c.random_iv
        c.auth_data = aad
        ct = c.update(plain) + c.final
        Base64.strict_encode64(iv + c.auth_tag + ct)
      end

      # nil when it cannot be read (another key, or the spec was changed).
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

    # The secrets table. A row as it is given out (row, all) never holds the
    # value, sealed or not.
    class Store
      def initialize(db:, cipher:)
        @db = db
        @cipher = cipher
      end

      # The one of this name, without its value: {name, spec (a Hash),
      # set_by (users.id), set_by_name, set_at, expires_at, last_used_at};
      # nil: none.
      def row(name) = shown(@db.secret(name))

      def all = @db.secrets.map { shown(_1) }

      # Puts the value under name, for spec, in place of the one there was.
      # Call inside DB#atomically to write it with its audit.
      def put(name, value, spec:, by:, expires_at: nil)
        raw = JSON.generate(spec)
        @db.put_secret(name, spec: raw, sealed: @cipher.encrypt(value, aad(name, raw)), set_by: by, expires_at: expires_at)
      end

      # False when there was none.
      def delete(name) = @db.delete_secret(name)

      # The value, read for a use of it: nil when there is none, or it was
      # given for another spec, or it cannot be read (another key).
      def value(name, spec:)
        r = @db.secret(name) or return nil
        return nil unless JSON.parse(r["spec"]) == spec
        @cipher.decrypt(r["sealed"], aad(name, r["spec"]))
      end

      def touch(name) = @db.touch_secret(name)

      private

      def shown(r) = r && r.except("sealed").merge("spec" => JSON.parse(r["spec"]))

      def aad(name, raw_spec) = "#{name}\n#{raw_spec}"
    end
  end
end
