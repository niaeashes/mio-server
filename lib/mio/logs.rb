module Mio
  # The server's log, kept in the DB (the logs table) as well as written to
  # stdout, so the family can read it in the app (GET /api/logs) to see
  # what happened and why: audit and debugging, inside the house only.
  #
  # Every line is tagged with the job and the session it was logged in,
  # taken from the context the workers set around a job (Inferences.with);
  # lines logged outside any job have neither. Lines may carry parts of the
  # conversation, so they are only shown to the family, never given to a
  # model or sent out.
  module Logs
    LEVELS = %w[debug info warn error fatal].freeze
    # A longer line (a backtrace, a long tool argument) is cut in the DB.
    MAX_CHARS = 4000
    PRUNE_SECONDS = 3600

    # A logger (debug / info / warn / error / fatal) that passes every line
    # to `logger` and records it. Recording never fails the caller: if the
    # DB cannot take a line, `logger` is told and the work goes on.
    class Recorder
      # Applied to every line before it goes anywhere (Credentials#mask).
      attr_writer :mask

      def initialize(logger, db:, keep_days:, clock: -> { Time.now })
        @logger = logger
        @db = db
        @keep_days = keep_days
        @clock = clock
        @pruned_at = nil
      end

      LEVELS.each do |level|
        define_method(level) do |message = nil, &block|
          message = block.call if message.nil? && block
          message = @mask.call(message.to_s) if @mask
          @logger&.public_send(level, message)
          record(level, message)
        end
      end

      private

      def record(level, message)
        ctx = Inferences.context
        @db.add_log(level: level, text: message.to_s[0, MAX_CHARS], job_id: ctx[:job_id], session: ctx[:session])
        prune
      rescue StandardError => e
        @logger&.error("could not record a log line: #{e.class}: #{e.message}")
      end

      # At the first line and then at most once every PRUNE_SECONDS.
      def prune
        now = @clock.call
        return if @pruned_at && now - @pruned_at < PRUNE_SECONDS
        @pruned_at = now
        @db.prune_logs(before: (now - @keep_days * 86_400).iso8601(3))
      end
    end
  end
end
