# frozen_string_literal: true

require "openssl"
require "rack/healthcheck/action"

module Rack
  module Healthcheck
    class Middleware
      BASIC_AUTH = %r{\A(?i:Basic) +([A-Za-z0-9+/]+={0,2})\z}
      private_constant :BASIC_AUTH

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
        digest = Rack::Healthcheck.configuration.complete_auth_digest
        headers = { "content-type" => "text/plain", "cache-control" => "no-store" }
        return [404, headers, ["Not Found"]] unless digest

        return run_complete(action, headers) if authorized?(authorization, digest)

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

      def authorized?(authorization, digest)
        return false unless authorization.is_a?(String)

        match = BASIC_AUTH.match(authorization.b)
        return false unless match

        # Unlike "m", "m0" rejects malformed Base64 instead of ignoring it.
        credentials = match[1].unpack1("m0")
        OpenSSL.fixed_length_secure_compare(OpenSSL::Digest.digest("SHA256", credentials), digest)
      rescue ArgumentError
        false
      end
    end
  end
end
