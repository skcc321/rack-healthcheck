# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class RedisClient < Base
        def initialize(name, optional: false, &resolve)
          raise ArgumentError, "a Redis client resolver block is required" unless resolve

          super(name, Type::CACHE, optional, nil)
          @resolve = resolve
        end

        private

        def check
          client = resolve_client
          return fail_with("Redis client resolution failed") unless client
          return fail_with("Redis PING failed") unless client.call_once("PING") == "PONG"

          @status = true
          @details = nil
        rescue StandardError
          fail_with("Redis PING failed")
        end

        def resolve_client
          client = @resolve.call
          return unless defined?(::RedisClient)

          client if client.is_a?(::RedisClient) || client.is_a?(::RedisClient::Pooled)
        rescue StandardError
          nil
        end

        def fail_with(details)
          @status = false
          @details = details
        end
      end
    end
  end
end
