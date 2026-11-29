# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class Redis < Base
        # Raised for a URL or option that Redis.new rejects, so that only those failures count as misconfiguration.
        class ConfigurationError < StandardError; end
        private_constant :ConfigurationError

        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol,String>] Hash with configs
        # @param optional [Boolean] Flag used to inform if this service is optional
        # @example
        # name = Redis
        # config = {
        #   url: "redis://localhost:6379",
        #   password: "pass",
        #   optional: true
        # }
        def initialize(name, config)
          super(name, Rack::Healthcheck::Type::CACHE, config[:optional], config[:url])
          @config = config
        end

        private

        def check
          super do
            # Loaded here, not at file load: a missing gem is then a LoadError (misconfigured), not a NameError.
            require "redis"
            redis = build_client
            begin
              redis.info
            ensure
              redis.close
            end
          end
        end

        def build_client
          ::Redis.new(config.except(:optional))
        rescue ArgumentError, URI::InvalidURIError => e
          raise ConfigurationError, e.message
        end

        # redis-rb 6 wraps redis-client errors in Redis::* errors, which wrap the socket error; the cause walk sees
        # all of them. redis-rb also reports a rejected password as Redis::CannotConnectError, so authentication
        # failures are withheld: they publish no code instead of a misleading connection_error. Permission failures
        # are withheld too, as a safeguard; redis-rb raises them as command errors, which have no code anyway.
        def error_code_for(error)
          classify_error(error,
                         timeout: [::RedisClient::TimeoutError, ::Redis::TimeoutError],
                         connection_error: [::RedisClient::ConnectionError, ::Redis::BaseConnectionError],
                         misconfigured: [ConfigurationError],
                         withhold: [::RedisClient::AuthenticationError, ::RedisClient::PermissionError])
        end
      end
    end
  end
end
