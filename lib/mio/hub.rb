module Mio
  # In-process pub/sub feeding the SSE connections.
  class Hub
    def initialize
      @subs = []
      @mutex = Mutex.new
      @status = { "text" => "", "queued" => 0 }
    end

    attr_reader :status

    def subscribe
      q = Thread::Queue.new
      @mutex.synchronize { @subs << q }
      q
    end

    def unsubscribe(q) = @mutex.synchronize { @subs.delete(q) }

    def publish(event, data)
      @status = data if event == "status"
      @mutex.synchronize { @subs.each { _1 << [event, data] } }
    end
  end
end
