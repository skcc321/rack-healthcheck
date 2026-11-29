# frozen_string_literal: true

require "timeout"
require "rack/healthcheck/action"

module Rack
  module Healthcheck
    class Middleware
      DIAGNOSTIC_LOCK = Mutex.new
      DIAGNOSTIC_WAIT = 0.1

      private_constant :DIAGNOSTIC_LOCK, :DIAGNOSTIC_WAIT

      def initialize(app, mount_at = nil)
        @app = app
        @mount_at = mount_at
      end

      def call(env)
        path = env["PATH_INFO"]
        request_method = env["REQUEST_METHOD"]

        mount_at = @mount_at.nil? ? Rack::Healthcheck::Action.mount_at : @mount_at
        action = Rack::Healthcheck::Action.get(path, request_method, mount_at: mount_at)
        return complete_response(action, env) if action.is_a?(Actions::Complete)

        action.send(request_method.downcase)
      rescue Rack::Healthcheck::Action::InvalidAction, Rack::Healthcheck::Actions::Base::InvalidRequestMethod
        @app.call(env)
      end

      private

      def complete_response(action, env)
        auth = Rack::Healthcheck.configuration.basic_auth
        headers = { "content-type" => "text/plain", "cache-control" => "no-store" }
        return [404, headers, ["Not Found"]] unless auth

        status, response_headers, body = auth.call(env) { run_complete(action, headers, env) }
        [status, response_headers.merge("cache-control" => "no-store"), body]
      end

      def run_complete(action, error_headers, env)
        events = Queue.new
        response = complete_result(action, error_headers) { |category, position| events << [category, position] }
        log_failures(events, env["rack.logger"], env["rack.errors"]) unless events.empty?
        response
      end

      def complete_result(action, error_headers, &)
        action.get(&)
      rescue Timeout::Error
        # Let the host's own timeout handling see request deadlines.
        raise
      rescue StandardError, NotImplementedError
        # Do not hand probe errors to a host error page that might print them.
        [500, error_headers, ["Internal Server Error"]]
      end

      def log_failures(events, logger, errors)
        # Sink errors and timeouts must not be confused with a host request deadline.
        # Bound the wait and never queue behind an already blocked diagnostic sink.
        start_diagnostic_writer(events, logger, errors)&.join(DIAGNOSTIC_WAIT)
      end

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
end
