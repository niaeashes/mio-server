module Mio
  # The workers mio.yml asks for, run together: woken together (any of
  # them may take what came), and one status for the app.
  class Workers
    attr_reader :all

    def initialize(workers, db:, hub:, chats: nil)
      @all = workers
      @db = db
      @hub = hub
      @chats = chats
      @all.each { _1.pool = self }
    end

    # The queue is made again first: the tasks that have not ended (Jobs#restore),
    # and the chat with what it left (Chats#nudge).
    def start
      @db.jobs.restore
      @chats&.nudge(startup: true)
      @all.each(&:start)
      publish_status
      self
    end

    def wake = @all.each(&:wake)

    # text: what the busiest worker of the highest priority is doing (the
    # chat's first).
    def publish_status
      text = @all.sort_by { Worker.rank(_1.takes.first) }.filter_map(&:current).first
      @hub.publish("status", self.class.status(@db, text, @chats))
    end

    # The status event. text: what is being done now. queued: jobs waiting.
    # research: tasks' jobs waiting or running (the key is from before;
    # apps read it). chat: how the chat stands (Chats#state).
    def self.status(db, text, chats)
      { "text" => text || "", "queued" => db.jobs.counts["queued"], "research" => db.jobs.task_count, "chat" => chats&.state }
    end
  end
end
