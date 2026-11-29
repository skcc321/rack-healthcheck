# frozen_string_literal: true

require "timeout"
require "rack/healthcheck/action"
require "rack/healthcheck/diagnostic_reporter"

module Rack
  module Healthcheck
    class Middleware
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
        DiagnosticReporter.call(events, env["rack.logger"], env["rack.errors"])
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
    end
  end
end
