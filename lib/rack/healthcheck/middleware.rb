# frozen_string_literal: true

require "rack/healthcheck/action"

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
        return complete_response(action, env["HTTP_AUTHORIZATION"]) if action.is_a?(Actions::Complete)

        action.send(request_method.downcase)
      rescue Rack::Healthcheck::Action::InvalidAction, Rack::Healthcheck::Actions::Base::InvalidRequestMethod
        @app.call(env)
      end

      private

      def complete_response(action, authorization)
        auth = Rack::Healthcheck.configuration.complete_auth
        headers = { "content-type" => "text/plain", "cache-control" => "no-store" }
        return [404, headers, ["Not Found"]] unless auth

        return run_complete(action, headers) if auth.authorized?(authorization)

        headers["www-authenticate"] = 'Basic realm="Healthcheck"'
        [401, headers, ["Unauthorized"]]
      end

      def run_complete(action, error_headers)
        status, headers, body = action.get
        [status, headers.merge("cache-control" => "no-store"), body]
      rescue StandardError, NotImplementedError
        # Do not hand probe errors to a host error page that might print them.
        [500, error_headers, ["Internal Server Error"]]
      end
    end
  end
end
