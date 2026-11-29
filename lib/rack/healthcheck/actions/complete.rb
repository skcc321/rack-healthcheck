# frozen_string_literal: true

require "json"
require "timeout"
require "rack/healthcheck/actions/base"
require "rack/healthcheck/checks/active_record"
require "rack/healthcheck/checks/sequel"
require "rack/healthcheck/checks/mongo_db"
require "rack/healthcheck/checks/rabbit_mq"
require "rack/healthcheck/checks/redis"
require "rack/healthcheck/checks/http_request"
require "rack/healthcheck/checks/http"
require "rack/healthcheck/checks/one_signal"
require "rack/healthcheck/checks/pusher"
require "rack/healthcheck/checks/twilio"
require "rack/healthcheck/checks/mailgunner"
require "rack/healthcheck/checks/oh_pipe"
require "rack/healthcheck/checks/geocoder"
require "rack/healthcheck/checks/elasticsearch"
require "rack/healthcheck/checks/s3"
require "rack/healthcheck/checks/flightaware"
require "rack/healthcheck/checks/marinetraffic"

module Rack
  module Healthcheck
    module Actions
      class Complete < Base
        REQUEST_LOCK = Mutex.new
        PUBLIC_FIELDS = %i[name type status optional time].flat_map { |key| [key, key.to_s.freeze] }.freeze
        class ProbeTimeout < StandardError; end

        private_constant :REQUEST_LOCK, :PUBLIC_FIELDS, :ProbeTimeout

        def get(&diagnostic)
          # Checks share mutable state. Keep the lock until the response has been serialized.
          REQUEST_LOCK.synchronize do
            perform(diagnostic)
            response(diagnostic)
          end
        end

        private

        def response(diagnostic)
          body = result(diagnostic)
          status = body[:status] ? 200 : 503
          [status, { "content-type" => "application/json" }, [body.to_json]]
        rescue Timeout::Error
          raise
        rescue StandardError, NotImplementedError
          diagnostic&.call("report_error")
          raise
        end

        def result(diagnostic)
          results = []
          status = true
          Rack::Healthcheck.configuration.checks.each.with_index(1) do |check, position|
            status = status == true && check.keep_in_pool?
            results << check_result(check, position, diagnostic)
          end

          {
            name: Rack::Healthcheck.configuration.app_name,
            status: status,
            version: Rack::Healthcheck.configuration.app_version,
            checks: results
          }
        end

        def check_result(check, position, diagnostic)
          entry = check.to_hash.slice(*PUBLIC_FIELDS)
          entry.merge!(http_fields(check))
          diagnostic&.call("check_failed", position) if false.equal?(entry.fetch(:status) { entry["status"] })
          entry
        end

        # Only the built-in HTTP check contributes fields beyond the allowlist, and only validated values.
        # Module#=== is used because an arbitrary object can override is_a?.
        def http_fields(check)
          return {} unless Checks::HTTP === check

          result = check.http_result
          fields = {}
          fields[:http_status] = result[:http_status] if Checks::HTTP.valid_status?(result[:http_status])
          fields[:error_code] = result[:error_code] if Checks::HTTP::ERROR_CODES.include?(result[:error_code])
          fields
        end

        def perform(diagnostic)
          # Do not let an asynchronous timeout interrupt worker registration or cleanup.
          Thread.handle_interrupt(Object => :never) { perform_checks(diagnostic) }
        end

        def perform_checks(diagnostic)
          started = 0
          finished = Queue.new
          threads = Rack::Healthcheck.configuration.checks.map.with_index(1) do |check, position|
            thread = Thread.new do
              # Suppress Ruby's raw exception report for this worker only.
              Thread.current.report_on_exception = false
              run_check(check, position, diagnostic)
            ensure
              finished << true
            end
            started += 1
            thread
          end

          Thread.handle_interrupt(Object => :immediate) { threads.each(&:join) }
        ensure
          # Wait for outstanding checks without re-raising their errors during cleanup.
          started.times { finished.pop }
        end

        def run_check(check, position, diagnostic)
          # Workers inherit the request mask; enable interrupts only during the probe.
          Thread.handle_interrupt(Object => :immediate) { check.run }
        rescue Timeout::Error
          diagnostic&.call("worker_timeout", position)
          # A probe timeout is not a deadline raised in the request thread.
          raise ProbeTimeout, "Health check timed out", cause: nil
        rescue StandardError, NotImplementedError
          diagnostic&.call("worker_error", position)
          raise
        end
      end
    end
  end
end
