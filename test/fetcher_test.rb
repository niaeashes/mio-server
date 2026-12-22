require_relative "test_helper"
require "socket"

# Fetcher against a server on this machine. The names resolve as the test
# says, and 127.0.0.1 stands in for a public address.
class FetcherTest < Minitest::Test
  def setup
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @requests = []
    @pages = {}
    @thread = Thread.new { serve }
  end

  def teardown
    @thread.kill
    @server.close
  end

  def serve
    loop do
      client = @server.accept
      head = +""
      head << client.gets.to_s until head.end_with?("\r\n\r\n") || client.eof?
      path = head[/\AGET (\S+)/, 1]
      @requests << [path, head[/^Host: (.*)\r$/i, 1]]
      client.write(@pages.fetch(path, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n"))
      client.close
    end
  end

  def page(path, body, type: "text/html; charset=utf-8", status: "200 OK", headers: {})
    extra = headers.map { "#{_1}: #{_2}\r\n" }.join
    @pages[path] = "HTTP/1.1 #{status}\r\nContent-Type: #{type}\r\nContent-Length: #{body.bytesize}\r\n#{extra}Connection: close\r\n\r\n#{body}"
  end

  NAMES = { "public.example" => ["127.0.0.1"], "other.example" => ["127.0.0.1"],
            "lan.example" => ["192.168.1.10"], "metadata.example" => ["169.254.169.254"],
            "mixed.example" => ["127.0.0.1", "10.0.0.1"] }.freeze

  def fetcher(max_chars: 3000)
    Mio::Fetcher.new(max_chars: max_chars, timeout: 5, resolve: ->(host) { NAMES.fetch(host, []) },
                     allow: ->(ip) { ip == "127.0.0.1" || Mio::Fetcher.public?(ip) })
  end

  def refused(pattern)
    error = assert_raises(RuntimeError) { yield }
    assert_match pattern, error.message
  end

  def url(path, host = "public.example") = "http://#{host}:#{@port}#{path}"

  def test_public_addresses
    %w[93.184.215.14 1.1.1.1 2606:4700::1111].each { assert Mio::Fetcher.public?(_1), _1 }
    %w[127.0.0.1 10.1.2.3 172.16.0.1 192.168.1.1 169.254.169.254 100.64.0.1 0.0.0.0 224.0.0.1 255.255.255.255
       ::1 :: fe80::1%en0 fd00::1 ff02::1 ::ffff:127.0.0.1 ::ffff:169.254.169.254 64:ff9b::a00:1 nonsense].each do
      refute Mio::Fetcher.public?(_1), _1
    end
  end

  def test_the_page_as_it_is_cut_at_max_chars
    page("/a", "<html><title>T</title><p>Hello</p></html>")
    assert_equal "<html><title>T</title><p>Hello</p></html>", fetcher.fetch(url("/a"))
    assert_equal [["/a", "public.example:#{@port}"]], @requests # the name, not the address, goes in Host
    page("/long", "あ" * 50)
    assert_equal "#{"あ" * 10}\n…(rest omitted)", fetcher(max_chars: 10).fetch(url("/long"))
  end

  def test_the_charset_the_page_names
    page("/sjis", "<meta charset=\"Shift_JIS\">#{"日本".encode("Shift_JIS")}".b, type: "text/html")
    assert_includes fetcher.fetch(url("/sjis")), "日本"
  end

  def test_a_name_that_is_not_public_is_never_connected_to
    %w[lan.example metadata.example mixed.example].each do |host|
      error = assert_raises(RuntimeError) { fetcher.fetch(url("/a", host)) }
      assert_match(/#{host} is not a public address/, error.message)
    end
    assert_empty @requests
  end

  def test_each_redirect_is_checked
    page("/a", "", status: "302 Found", headers: { "Location" => "/b" })
    page("/b", "", status: "301 Moved Permanently", headers: { "Location" => url("/c", "other.example") })
    page("/c", "done", type: "text/plain")
    assert_equal "done", fetcher.fetch(url("/a"))

    page("/inside", "", status: "302 Found", headers: { "Location" => "http://metadata.example/latest/meta-data/" })
    refused(/not a public address/) { fetcher.fetch(url("/inside")) }
    page("/file", "", status: "302 Found", headers: { "Location" => "file:///etc/passwd" })
    refused(/only http and https/) { fetcher.fetch(url("/file")) }
    page("/loop", "", status: "302 Found", headers: { "Location" => "/loop" })
    refused(/too many redirects/) { fetcher.fetch(url("/loop")) }
  end

  def test_only_text
    page("/img", "\x89PNG".b, type: "image/png")
    refused(/not a text page/) { fetcher.fetch(url("/img")) }
    page("/json", "{}", type: "application/ld+json")
    assert_equal "{}", fetcher.fetch(url("/json"))
    refused(/answered 404/) { fetcher.fetch(url("/missing")) }
  end
end
