# frozen_string_literal: true

require "rack/auth/basic"
require "rack/utils"

module Rack
  module Healthcheck
    # Internal verifier for the detailed route.
    class BasicAuth
      def self.build(options)
        return unless options.is_a?(Hash)

        case options
        in { username: String => username, password: String => password, **nil }
          return if username.b.include?(":")

          credentials = "#{username.b}:#{password.b}"
        in { credentials: String => combined, **nil }
          credentials = combined.b
        else
          return
        end
        return unless valid_credentials?(credentials)

        new(credentials).freeze
      end

      def self.valid_credentials?(credentials)
        return false unless /\A[ -~]+\z/.match?(credentials)

        username, separator, password = credentials.partition(":")
        !separator.empty? && !username.strip.empty? && !password.strip.empty?
      end

      private_class_method :new

      def initialize(credentials)
        username, _, password = credentials.partition(":")
        @username = username.freeze
        @password = password.freeze
      end

      def call(env, &app)
        header = env["HTTP_AUTHORIZATION"]
        authorization = header.b if header.is_a?(String)
        _, token = authorization&.split(" ", 2)
        # Rack 3.2 expects a token after Basic; let it reject a bare scheme as a bad request.
        authorization = "" if authorization && !token
        handler = Rack::Auth::Basic.new(app, "Healthcheck") do |username, password|
          credentials = "#{username.b}:#{password.b}"
          # Rack decodes the token. Require its canonical encoding without decoding twice.
          next false unless token == [credentials].pack("m0")

          matches?(username, password)
        end
        handler.call(env.merge("HTTP_AUTHORIZATION" => authorization))
      end

      def inspect
        "#<#{self.class}>"
      end

      private

      def matches?(username, password)
        Rack::Utils.secure_compare(username, @username) & Rack::Utils.secure_compare(password, @password)
      end
    end
    private_constant :BasicAuth
  end
end
