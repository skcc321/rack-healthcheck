# frozen_string_literal: true

module Rack
  module Healthcheck
    class DiagnosticReporter
      DIAGNOSTIC_LOCK = Mutex.new
      DIAGNOSTIC_WAIT = 0.1

      private_constant :DIAGNOSTIC_LOCK, :DIAGNOSTIC_WAIT

      def self.call(events, logger, errors)
        return if events.empty?

        # Sink errors and timeouts must not be confused with a host request deadline.
        # Bound the wait and never queue behind an already blocked diagnostic sink.
        start_diagnostic_writer(events, logger, errors)&.join(DIAGNOSTIC_WAIT)
      end

      class << self
        private

        def start_diagnostic_writer(events, logger, errors)
          Thread.new do
            Thread.current.report_on_exception = false
            next unless DIAGNOSTIC_LOCK.try_lock

            begin
              write_diagnostic(logger, errors, *events.pop) until events.empty?
            ensure
              DIAGNOSTIC_LOCK.unlock
            end
          end
        rescue ThreadError
          # If a diagnostic writer cannot be started, keep the original response.
        end

        def write_diagnostic(logger, errors, category, position)
          message = "rack-healthcheck failure=#{category}"
          message += " check=#{position}" if position
          if logger
            logger.warn(message)
          else
            errors&.puts(message)
          end
        # This runs only in the diagnostic writer. Even exceptions outside StandardError
        # must not escape its join; deadlines raised on the request thread still propagate.
        rescue Exception # rubocop:disable Lint/RescueException
          # Logging is best-effort. Do not report the sink's exception or retry elsewhere.
        end
      end
    end
    private_constant :DiagnosticReporter
  end
end
