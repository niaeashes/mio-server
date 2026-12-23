require "json"

module Mio
  # The body of GET /api/events (App#events): streams what the Hub
  # publishes to one client as Server-Sent Events, until the client goes
  # away or the server begins shutting down.
  class SSEBody
    PING_SECONDS = 15

    # Set from a signal handler when the server starts shutting down (see
    # config/puma.rb). Only a flag: Mutex is not allowed in trap context.
    @stopping = false
    class << self
      attr_accessor :stopping
    end

    def initialize(hub) = @hub = hub

    # Ends by itself once shutdown begins; otherwise the server would wait
    # for this never-ending response.
    def each
      q = @hub.subscribe
      yield "retry: 3000\n\n"
      yield frame("status", @hub.status)
      idle = 0
      until self.class.stopping
        ev = q.pop(timeout: 1)
        if ev
          idle = 0
          yield frame(*ev)
        elsif (idle += 1) >= PING_SECONDS
          idle = 0
          yield ": ping\n\n"
        end
      end
    ensure
      @hub.unsubscribe(q) if q
    end

    private

    def frame(event, data) = "event: #{event}\ndata: #{JSON.generate(data)}\n\n"
  end
end
