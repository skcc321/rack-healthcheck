# frozen_string_literal: true

require "openssl"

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

      def authorized?(authorization)
        return false unless authorization.is_a?(String)

        match = HEADER.match(authorization.b)
        return false unless match

        # Unlike "m", "m0" rejects malformed Base64 instead of ignoring it.
        credentials = match[1].unpack1("m0")
        return false unless BasicAuth.valid_credentials?(credentials)

        OpenSSL.fixed_length_secure_compare(tag(credentials), @verifier)
      rescue ArgumentError
        false
      end

      def inspect
        "#<#{self.class}>"
      end

      private

      def tag(credentials)
        OpenSSL::HMAC.digest("SHA256", @key, credentials)
      end
    end
    private_constant :BasicAuth
  end
end
