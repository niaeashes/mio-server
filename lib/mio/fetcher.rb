require "ipaddr"
require "net/http"
require "socket"
require "timeout"
require "uri"

module Mio
  # The way out to the Web that is built in, besides the HTTP toolsets the
  # user approved.
  # Only the Tools hold it (web_fetch: tools/web.rb).

  # Reads a page for web_fetch: the body as the server sent it, cut at
  # max_chars. HTML is not turned into text.
  #
  # Only public addresses are connected to. The host is resolved here and
  # the connection goes to the very address that was checked, so a name
  # that resolves differently the second time gains nothing; each redirect
  # is checked the same way. A URL the user gave that points into their own
  # network is refused too: it cannot be told apart from one a page planted.
  class Fetcher
    MAX_REDIRECTS = 5
    TEXT = %r{\Atext/|\Aapplication/(?:[\w.-]+\+)?(?:xml|json)\z}
    # Not reachable from the Internet, or not meant to be connected to:
    # this host, the LAN, link-local (cloud metadata), CGNAT, documentation
    # and benchmark ranges, multicast, reserved, NAT64.
    NON_PUBLIC = %w[
      0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
      192.0.0.0/24 192.0.2.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24
      203.0.113.0/24 224.0.0.0/4 240.0.0.0/4
      ::/128 ::1/128 64:ff9b::/96 64:ff9b:1::/48 100::/64 2001::/23 2001:db8::/32
      fc00::/7 fe80::/10 ff00::/8
    ].map { IPAddr.new(_1) }.freeze

    def self.truncate(text, max)
      text.length > max ? "#{text[0, max]}\n…(rest omitted)" : text
    end

    def self.public?(address)
      ip = IPAddr.new(address.to_s.split("%", 2).first)
      ip = ip.native # an IPv4-mapped IPv6 address is its IPv4 one
      NON_PUBLIC.none? { _1.family == ip.family && _1.include?(ip) }
    rescue IPAddr::Error
      false
    end

    def self.resolve(host) = Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map(&:ip_address).uniq

    # resolve: host => addresses; allow: whether an address may be connected
    # to. Both are for tests.
    def initialize(max_chars:, timeout:, logger: nil, resolve: self.class.method(:resolve), allow: self.class.method(:public?))
      @max_chars = max_chars
      @timeout = timeout
      @logger = logger
      @resolve = resolve
      @allow = allow
    end

    # The page's text, cut at max_chars. Raises with what went wrong.
    def fetch(url)
      Timeout.timeout(@timeout, Timeout::Error, "timeout after #{@timeout}s") do
        uri = URI.parse(url)
        (MAX_REDIRECTS + 1).times do
          raise "only http and https URLs can be fetched" unless uri.is_a?(URI::HTTP) && uri.hostname
          got = get(uri, address(uri.hostname))
          return got if got.is_a?(String)
          uri = got
        end
        raise "too many redirects"
      end
    end

    private

    def address(host)
      addresses = begin
        @resolve.(host)
      rescue SocketError
        []
      end
      raise "#{host} could not be resolved" if addresses.empty?
      unless addresses.all? { @allow.(_1) }
        raise "#{host} is not a public address: only public addresses are fetched"
      end
      addresses.first
    end

    # The text, or where the page redirects to.
    def get(uri, ip)
      http = Net::HTTP.new(uri.hostname, uri.port, nil) # nil: no proxy, so the address is the one checked
      http.ipaddr = ip
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = http.read_timeout = http.ssl_timeout = @timeout
      req = Net::HTTP::Get.new(uri, { "Accept" => "text/html, text/*;q=0.9, */*;q=0.1", "User-Agent" => "Mozilla/5.0 (compatible)" })
      http.start do
        http.request(req) do |res|
          case res
          when Net::HTTPRedirection
            location = res["location"] or raise "the server answered #{res.code} with no Location"
            return URI.join(uri.to_s, location)
          when Net::HTTPSuccess
            type = res.content_type
            raise "not a text page (#{type})" if type && !type.match?(TEXT)
            return self.class.truncate(decode(read(res), res.type_params["charset"]), @max_chars)
          else
            raise "the server answered #{res.code}"
          end
        end
      end
    end

    # Enough bytes for max_chars characters (at most 4 bytes each), no more.
    def read(res)
      limit = @max_chars * 4
      body = +""
      res.read_body do |chunk|
        body << chunk
        break if body.bytesize >= limit
      end
      body.byteslice(0, limit)
    end

    # As UTF-8, in the charset the header names or, failing that, the page's
    # <meta charset>.
    def decode(bytes, charset)
      charset ||= bytes.byteslice(0, 2048).force_encoding(Encoding::BINARY)[/<meta[^>]+charset=["']?([\w-]+)/i, 1]
      encoding = (Encoding.find(charset.to_s) rescue Encoding::UTF_8)
      text = bytes.force_encoding(encoding)
      text = text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace) unless encoding == Encoding::UTF_8
      text.scrub
    end
  end
end
