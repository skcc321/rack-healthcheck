# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class Redis < Base
        # Distinguish invalid configuration from errors raised while running INFO.
        class ConfigurationError < StandardError; end
        private_constant :ConfigurationError

        attr_reader :config

        # @param name [String]
        # @param config [Hash] Redis connection options, or one app-owned :client or :pool, plus :optional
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
            if config.key?(:client)
              validate_borrowed_options(:client)
              probe_client(config[:client])
            elsif config.key?(:pool)
              validate_borrowed_options(:pool)
              probe_pool
            else
              probe_new_client
            end
          end
        end

        def validate_borrowed_options(source)
          return if (config.keys - [source, :optional]).empty?

          raise ConfigurationError, "Use either client or pool without Redis connection options"
        end

        def probe_client(client)
          # Check the actual type: a ConnectionPool::Wrapper forwards is_a? to a leased client.
          case client
          when ::Redis then client.info
          else raise ConfigurationError, "Expected a redis-rb Redis client"
          end
        end

        def probe_pool
          require "connection_pool"
          pool = config[:pool]
          case pool
          when ::ConnectionPool then pool.with { |client| probe_client(client) }
          else raise ConfigurationError, "Expected a ConnectionPool of redis-rb clients"
          end
        end

        def probe_new_client
          redis = build_client
          begin
            redis.info
          ensure
            redis.close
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
