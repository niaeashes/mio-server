require "json"
require "net/http"
require "time"
require "uri"
require_relative "secrets"

module Mio
  # The secrets toolsets use (Secrets), entered by the user in the app and
  # never seen by a model.
  #
  # - What a credential is for is fixed in code: a toolset declares a Slot
  #   (name, how it is used, where it may go), which is the spec its secret
  #   is bound to. Mio can only ask for a declared slot (request_credential),
  #   which the chat tells the user of; a user enters the value in the app
  #   and it goes straight to the server (PUT /api/credentials/<name>), never
  #   through a message.
  # - That it was asked for is the waiting call (a request_credential with no
  #   result yet), not a state kept here: list reads it from there.
  # - Write only: nothing returns the value. The only use is a header on an
  #   https request to the slot's origin, made by HTTP below, for the
  #   toolset the slot belongs to. No body, query, URL or environment.
  # - A different use or origin is a different slot: a set value is never
  #   re-pointed (Secrets binds it to its spec).
  # - Every use, and every change, is recorded in the audit (Audit),
  #   without the value.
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

    # The credentials: each slot's secret (Secrets), bound to the slot's
    # spec. A slot stands as none / requested (a request_credential waits
    # for it) / set / expired.
    class Store
      # cipher: a Secrets::Cipher.
      def initialize(db:, cipher:, slots:, logger: nil, clock: -> { Time.now })
        @db = db
        @secrets = Secrets::Store.new(db: db, cipher: cipher)
        @slots = slots
        @logger = logger
        @clock = clock
      end

      # slots: [Slot], or a callable giving them (toolsets approved later).
      def slot_map = (@slots.respond_to?(:call) ? @slots.call : @slots).to_h { [_1.name, _1] }
      def slot(name) = slot_map[name]
      def slots = slot_map.values

      # Mio asks the user for a declared slot (request_credential): recorded
      # in the audit, as nothing else is kept of it. again: the one set did
      # not work, so its value is erased. False for an unknown name.
      def request(name, again: false)
        s = slot(name) or return false
        @db.atomically do
          was = status(name)
          @secrets.delete(name) if again
          Audit.record(@db, "credential_requested", { "name" => name, "toolset" => s.toolset, "origin" => s.origin,
                                                      "again" => again, "was" => was })
        end
        true
      end

      # The user's value (the app), in place of the one there was. by: who
      # did (users.id). expires_at: ISO8601 or nil.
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
          was = status(name)
          @secrets.put(name, value, spec: s.spec, by: by, expires_at: expires_at)
          Audit.record(@db, "credential_set", { "name" => name, "toolset" => s.toolset, "origin" => s.origin, "by" => by,
                                                "expires_at" => expires_at, "was" => was })
        end
        entry(s)
      end

      # Erases the value. by: who did (users.id). False when there was
      # none.
      def revoke(name, by: nil)
        @db.atomically do
          was = status(name)
          next false unless @secrets.delete(name)
          Audit.record(@db, "credential_revoked", { "name" => name, "by" => by, "was" => was })
          true
        end
      end

      # What may be shown: no value, ever.
      def list = slots.map { entry(_1) }

      # none / requested / set / expired
      def status(name)
        r = @secrets.row(name)
        if r && (s = slot(name)) && r["spec"] == s.spec
          return r["expires_at"] && Time.iso8601(r["expires_at"]) <= @clock.call ? "expired" : "set"
        end
        waiting_call(name) ? "requested" : "none"
      end

      def usable?(name) = status(name) == "set"

      # The request_credential calls for it that tasks' jobs wait on
      # (waiting_calls): their ids.
      def asked_by(name) = waiting_calls(name).map { _1[:call] }

      # [header, value] for a request to url by toolset's tool; raises when
      # it may not be used there. Records the use, before it is made: when
      # it cannot be recorded, it is not made.
      def header_for(name, url:, toolset:, tool:)
        s = slot(name) or raise Error, "no credential named #{name}"
        raise Error, "#{name} belongs to #{s.toolset}, not #{toolset}" unless s.toolset == toolset
        raise Error, "#{name} may only go to #{s.origin}" unless Credentials.origin(url) == s.origin
        state = status(name)
        r = @secrets.row(name)
        raise Error, "#{name} was asked for another use; ask again" if r && r["spec"] != s.spec
        raise Error, "#{name} is #{state}" unless state == "set"
        value = @secrets.value(name, spec: s.spec) or raise Error, "#{name} cannot be read (another key?)"
        @db.atomically do
          @secrets.touch(name)
          Audit.record(@db, "credential_used", { "name" => name, "toolset" => toolset, "tool" => tool, "origin" => s.origin })
        end
        [s.header, s.scheme ? "#{s.scheme} #{value}" : value]
      end

      private

      def entry(s)
        r = @secrets.row(s.name) || {}
        call = waiting_call(s.name)
        { "name" => s.name, "toolset" => s.toolset, "purpose" => call&.dig(:about) || s.purpose, "origin" => s.origin,
          "header" => s.header, "scheme" => s.scheme, "status" => status(s.name), "requested_at" => call&.dig(:at),
          "set_by" => r["set_by_name"], "set_at" => r["set_at"], "expires_at" => r["expires_at"], "last_used_at" => r["last_used_at"] }
      end

      def waiting_call(name) = waiting_calls(name).first

      # The request_credential calls for it that tasks' jobs wait on
      # (Records.waiting_call), oldest first: {call, task, about, at}.
      def waiting_calls(name)
        @db.open_tasks.filter_map do |task|
          next unless task["session_id"]
          call = Records.waiting_call(@db.session_records([task["session_id"]]))
          next unless call && call.dig("function", "name") == "request_credential" &&
                      call.dig("function", "arguments", "name").to_s.strip == name
          { call: call["id"], task: task["id"], about: call.dig("function", "arguments", "about"),
            at: @db.record(call["since"])&.dig("created_at") }
        end
      end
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
