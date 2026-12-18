require "securerandom"

module Mio
  # Every id Mio gives: of a record, a session, a task, an event, a tool
  # call, a user... A UUIDv7 (RFC 9562), never given before, in lowercase.
  #
  # Ids are made in order: one made later sorts after one made before, as
  # text, within one millisecond too (a counter in rand_a, RFC 9562 6.2
  # method 1) and when the clock goes back (an id never sorts before the
  # last one made, nor before any the DB holds: DB#initialize gives them to
  # past). So ordering by id is ordering by when each was made.
  #
  # A model is shown an id short: its last SHORT hex digits, which are
  # random (the first are the time, alike for ids made close together). A
  # tool takes either form from a model (parse), and finds what it names
  # among its own kind only (a task among the tasks).
  module ID
    SHORT = 8
    FULL = /\A\h{8}-\h{4}-7\h{3}-[89ab]\h{3}-\h{12}\z/
    SHORTENED = /\A\h{#{SHORT}}\z/
    COUNTER_MAX = 0xfff

    @mutex = Mutex.new
    @last = [0, 0] # [milliseconds, counter] of the last id made, or the latest held

    class << self
      # A new id.
      def new
        @mutex.synchronize do
          ms, counter = @last
          now = Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)
          if now > ms
            ms = now
            counter = SecureRandom.random_number(COUNTER_MAX / 2) # room to count up within the millisecond
          elsif counter < COUNTER_MAX
            counter += 1
          else
            ms += 1
            counter = 0
          end
          @last = [ms, counter]
          build(ms, counter)
        end
      end

      # Ids made from now on sort after this one (an id kept from before).
      def past(id)
        return unless FULL.match?(id.to_s)
        hex = id.delete("-")
        held = [hex[0, 12].to_i(16), hex[13, 3].to_i(16)]
        @mutex.synchronize { @last = held if (held <=> @last).positive? }
      end

      # The id as a model is shown it.
      def short(id) = id && id.to_s.chars.last(SHORT).join

      # What a model wrote for an id ("#" before it, spaces and case aside):
      # the id, or its short form, or nil when it is neither.
      def parse(text)
        t = text.to_s.strip.delete_prefix("#").downcase
        t if FULL.match?(t) || SHORTENED.match?(t)
      end

      private

      def build(ms, counter)
        rand_b = (0b10 << 62) | SecureRandom.random_number(1 << 62)
        hex = ms.to_s(16).rjust(12, "0") + "7" + counter.to_s(16).rjust(3, "0") + rand_b.to_s(16)
        "#{hex[0, 8]}-#{hex[8, 4]}-#{hex[12, 4]}-#{hex[16, 4]}-#{hex[20, 12]}"
      end
    end
  end
end
