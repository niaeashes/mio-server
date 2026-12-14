require "time"
require "date"

module Mio
  # Reminders: things the family asked Mio to do at a set time ("tell me the
  # weather at 7 tomorrow"). Unlike the heartbeat they always run, quiet hours
  # and conversations notwithstanding, and always say something.
  #
  # Kept in the reminders table. The heartbeat thread calls fire every minute;
  # each due reminder becomes a "reminder" job, then a one-off one is marked
  # done and a repeating one moves on to its next time.
  #
  # Late (the server was stopped or asleep): within GRACE_SECONDS it simply
  # runs. A one-off one later than that still runs once, and Mio says it is
  # late. A repeating one runs at most once for the missed times, and only if
  # the latest of them is within GRACE_SECONDS; the others are skipped.
  class Reminders
    MAX_ITEMS = 20
    MAX_CHARS = 200
    GRACE_SECONDS = 3600
    REPEATS = { "daily" => "every day", "weekdays" => "weekdays", "weekly" => "every week" }.freeze

    # ISO8601, seconds and offset optional (local time without an offset).
    def self.parse_time(text)
      m = text.to_s.strip.match(/\A(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d)(?::(\d\d)(?:\.\d+)?)?\s*(Z|[+-]\d\d:?\d\d)?\z/i)
      raise ArgumentError, "at must be an ISO8601 date and time (e.g. 2026-12-13T07:00:00+09:00)" unless m
      y, mo, d, h, mi, s = m.captures.first(6).map(&:to_i)
      zone = m[7] && (m[7].upcase == "Z" ? "+00:00" : m[7].sub(/(\d\d)(\d\d)\z/, '\1:\2'))
      Time.new(y, mo, d, h, mi, s, zone).localtime
    rescue ArgumentError => e
      raise if e.message.start_with?("at ")
      raise ArgumentError, "at is not a valid date and time"
    end

    # The first time to run: a "weekdays" one set on a weekend moves to Monday.
    def self.first_due(time, repeat) = repeat == "weekdays" && weekend?(time) ? next_due(time, repeat) : time

    # The next time after `time`, at the same local clock time.
    def self.next_due(time, repeat)
      date = time.to_date + (repeat == "weekly" ? 7 : 1)
      date += 1 while repeat == "weekdays" && (date.saturday? || date.sunday?)
      Time.new(date.year, date.month, date.day, time.hour, time.min, time.sec)
    end

    def self.weekend?(time) = time.saturday? || time.sunday?

    def initialize(db:, clock: -> { Time.now })
      @db = db
      @clock = clock
    end

    # Pending reminders, soonest first: what the tool numbers 1, 2, ...
    def list = @db.pending_reminders.sort_by { [Time.iso8601(_1["due_at"]), _1["id"]] }

    def add(at:, text:, repeat: nil, requested_by: nil)
      text = text.to_s.gsub(/\s+/, " ").strip
      repeat = repeat.to_s.strip.downcase
      repeat = nil if repeat.empty? || repeat == "none"
      raise ArgumentError, "text is empty" if text.empty?
      raise ArgumentError, "text can be at most #{MAX_CHARS} characters" if text.length > MAX_CHARS
      raise ArgumentError, "repeat must be one of daily / weekdays / weekly" if repeat && !REPEATS.key?(repeat)
      due = self.class.parse_time(at)
      raise ArgumentError, "#{Agent.stamp(due.iso8601)} has already passed" if due <= @clock.call
      raise ArgumentError, "There can be at most #{MAX_ITEMS} reminders. Remove one first" if list.size >= MAX_ITEMS
      @db.add_reminder(due_at: self.class.first_due(due, repeat).iso8601, text: text, repeat: repeat, requested_by: requested_by)
    end

    # n: 1-based, as numbered in the tool's output.
    def remove(n)
      r = list[n - 1] if n.positive?
      raise ArgumentError, "There is no reminder number #{n}" unless r
      @db.delete_reminder(r["id"])
      r
    end

    # "2026-12-13(Sun) 07:00 every day Look up the weather and report it (requested by Emma)"
    def self.describe(r)
      parts = [Agent.stamp(r["due_at"]), REPEATS[r["repeat"]], r["text"]].compact.join(" ")
      r["requested_by"].to_s.empty? ? parts : "#{parts} (requested by #{r["requested_by"]})"
    end

    # Queues a job for every due reminder and moves it on. Returns the
    # payloads of the queued jobs.
    def fire(now = @clock.call)
      list.select { Time.iso8601(_1["due_at"]) <= now }.filter_map do |r|
        due = Time.iso8601(r["due_at"])
        if r["repeat"]
          # Only the latest of the times passed may run.
          following = self.class.next_due(due, r["repeat"])
          due, following = following, self.class.next_due(following, r["repeat"]) while following <= now
          payload = now - due <= GRACE_SECONDS ? payload(r, due, now) : nil
          @db.fire_reminder(r["id"], payload, next_due_at: following.iso8601)
        else
          payload = payload(r, due, now)
          @db.fire_reminder(r["id"], payload, done_at: now.iso8601)
        end
        payload
      end
    end

    private

    def payload(r, due, now)
      { "reminder_id" => r["id"], "text" => r["text"], "repeat" => r["repeat"], "requested_by" => r["requested_by"],
        "due_at" => due.iso8601, "late_minutes" => ((now - due) / 60).floor }
    end
  end
end
