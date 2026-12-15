require "time"

module Mio
  # Wakes up every interval and, when nobody is waiting and the family is not
  # mid-conversation, queues a heartbeat job: its input is heartbeat.md as it
  # is then, and it is said only when there is something to tell (tell_if;
  # otherwise the model answers Prompts::NOTHING_TO_SAY and nothing is shown).
  #
  # A heartbeat that is due but blocked (busy, conversation, quiet hours) is
  # not dropped; it runs at the first minute the block lifts. The last run
  # time is kept in the DB, so restarts neither run it at once nor catch up.
  #
  # The same minute loop first has the Router hand out the tasks whose time
  # has come (Router#dispatch). Those are never blocked: they only wait in
  # the queue behind running jobs.
  class Heartbeat
    META_KEY = "heartbeat_last_at"
    CHECK_SECONDS = 60

    # The checklist, without HTML comments; nil when missing or empty.
    def self.checklist(path)
      text = File.exist?(path) ? File.read(path) : ""
      text = text.gsub(/<!--.*?-->/m, "").strip
      text.empty? ? nil : text
    end

    # The "- " items of heartbeat.md (outside HTML comments), for the
    # edit_heartbeat tool. Other lines and the comments are kept as they are.
    class Items
      MAX_ITEMS = 20
      MAX_CHARS = 200
      ITEM = /\A\s*[-*]\s+(\S.*?)\s*\z/

      def initialize(path) = @path = path

      def list = item_lines.map { _2 }

      def add(text)
        text = text.to_s.gsub(/\s+/, " ").strip
        raise ArgumentError, "the item is empty" if text.empty?
        raise ArgumentError, "an item can be at most #{MAX_CHARS} characters" if text.length > MAX_CHARS
        raise ArgumentError, "There can be at most #{MAX_ITEMS} items. Remove one first" if list.size >= MAX_ITEMS
        body = read
        body += "\n" unless body.empty? || body.end_with?("\n")
        File.write(@path, "#{body}- #{text}\n")
        text
      end

      # n: 1-based, as numbered in the tool's output.
      def remove(n)
        index, text = item_lines[n - 1] if n.positive?
        raise ArgumentError, "There is no item number #{n}" unless index
        lines = read.lines
        lines.delete_at(index)
        File.write(@path, lines.join)
        text
      end

      private

      def read = File.exist?(@path) ? File.read(@path) : ""

      # [[line index, item text], ...]. Comments are blanked out first, keeping
      # the line structure, so "- " lines inside them are not items.
      def item_lines
        masked = read.gsub(/<!--.*?-->/m) { _1.gsub(/[^\n]/, " ") }
        masked.lines.each_with_index.filter_map { |line, i| (m = line.chomp.match(ITEM)) && [i, m[1]] }
      end
    end

    # "22:00-07:00" contains 23:30 and 06:59 but not 07:00.
    def self.quiet?(spec, time)
      m = spec.to_s.strip.match(/\A(\d{1,2}):(\d{2})\s*-\s*(\d{1,2}):(\d{2})\z/) or return false
      from = m[1].to_i * 60 + m[2].to_i
      to = m[3].to_i * 60 + m[4].to_i
      now = time.hour * 60 + time.min
      from <= to ? (from <= now && now < to) : (now >= from || now < to)
    end

    # router: a Router with a db, which hands out scheduled tasks.
    def initialize(db:, worker:, config:, logger: nil, clock: -> { Time.now }, router: nil)
      @db = db
      @worker = worker
      @config = config
      @logger = logger
      @clock = clock
      @router = router
    end

    def start
      heartbeat = @config.heartbeat_interval.positive?
      return self unless heartbeat || @router
      @db.set_meta(META_KEY, @clock.call.iso8601) if heartbeat && !@db.meta(META_KEY)
      @thread = Thread.new do
        loop do
          sleep CHECK_SECONDS
          begin
            dispatch
          rescue StandardError => e
            @logger&.error("dispatch: #{e.class}: #{e.message}")
          end
          tick
        rescue StandardError => e
          @logger&.error("heartbeat: #{e.class}: #{e.message}")
        end
      end
      @thread.name = "mio-heartbeat"
      self
    end

    def stop = @thread&.kill

    # Has the Router queue a job for every task whose time has come;
    # returns their payloads.
    def dispatch(now = @clock.call)
      return [] unless @router
      fired = @router.dispatch(now)
      return fired if fired.empty?
      @worker.wake
      @worker.publish_status
      fired
    end

    # Returns why nothing was queued, or :queued.
    def tick(now = @clock.call)
      return :off if @config.heartbeat_interval <= 0
      last = @db.meta(META_KEY)
      return :not_due if last && now - Time.iso8601(last) < @config.heartbeat_interval
      return :quiet if self.class.quiet?(@config.heartbeat_quiet, now)
      return :busy if @db.busy?
      recent = @db.last_user_message_at
      return :conversation if recent && now - Time.iso8601(recent) < @config.heartbeat_idle_minutes * 60
      @db.set_meta(META_KEY, now.iso8601)
      # Nothing to check: no inference at all.
      checklist = self.class.checklist(@config.heartbeat_path) or return :empty
      m = (@router || Router.new(llm: nil, logger: @logger)).assign({ "question" => "the heartbeat checklist" })
      # Said in the chat only when there is something to tell.
      @db.enqueue(0, mindset: m.name, input: Prompts.heartbeat(checklist), tell: "tell_if")
      @logger&.info("heartbeat queued")
      @worker.wake
      @worker.publish_status
      :queued
    end
  end
end
