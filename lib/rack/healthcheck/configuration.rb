# frozen_string_literal: true

require "openssl"

module Rack
  module Healthcheck
    # This class is responsible by keep all services that the healthcheck needs to verify
    #
    # app_name [String] This value is used only in complete check result
    # app_version [String] This value is used only in complete check result
    # checks [Array] Array that contains all services that healthcheck needs to verify
    # @example
    # app_name = "Rack Healthcheck"
    # app_version = 1.0
    # checks = [
    #   Rack::Healthcheck::Checks::ActiveRecord.new("database"),
    #   Rack::Healthcheck::Checks::Redis.new("redis", {})
    # ]
    class Configuration
      attr_accessor :app_name, :app_version
      attr_reader :complete_auth_digest
      attr_writer :checks

      def checks
        @checks || []
      end

      def configure_complete_auth(username: nil, password: nil, **extra)
        @complete_auth_digest = extra.empty? ? credential_digest(username, password) : nil
        nil
      end

      private

      def credential_digest(username, password)
        return unless valid_credential?(username) && !username.b.include?(":") && valid_credential?(password)

        OpenSSL::Digest.digest("SHA256", "#{username.b}:#{password.b}").freeze
      end

      def valid_credential?(value)
        value.is_a?(String) && /\A[ -~]+\z/.match?(value.b) && !value.b.strip.empty?
      end
    end
  end
end
