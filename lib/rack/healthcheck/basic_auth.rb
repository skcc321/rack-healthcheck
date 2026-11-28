# frozen_string_literal: true

require "openssl"
require "rack/auth/basic"

module Rack
  module Healthcheck
    # Internal verifier for the detailed route. Never retains the raw credentials.
    class BasicAuth
      HEADER = %r{\A(?i:Basic) +([A-Za-z0-9+/]+={0,2})\z}
      private_constant :HEADER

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
        # An ephemeral key protects the tag without an expensive KDF on each request.
        @key = OpenSSL::Random.random_bytes(32).freeze
        @verifier = tag(credentials).freeze
      end

      def call(env, &app)
        # Rack's decoder is permissive. Reject malformed input before handing it
        # to Rack, and only accept the standard Authorization header.
        authorization = env["HTTP_AUTHORIZATION"]
        authorization = nil unless valid_header?(authorization)
        handler = Rack::Auth::Basic.new(app, "Healthcheck", &method(:matches?))
        handler.call(env.merge("HTTP_AUTHORIZATION" => authorization))
      end

      def inspect
        "#<#{self.class}>"
      end

      private

      def valid_header?(authorization)
        return false unless authorization.is_a?(String)

        match = HEADER.match(authorization.b)
        match && BasicAuth.valid_credentials?(match[1].unpack1("m0"))
      rescue ArgumentError
        false
      end

      def matches?(username, password)
        OpenSSL.fixed_length_secure_compare(tag("#{username.b}:#{password.b}"), @verifier)
      end

      def tag(credentials)
        OpenSSL::HMAC.digest("SHA256", @key, credentials)
      end
    end
    private_constant :BasicAuth
  end
end
