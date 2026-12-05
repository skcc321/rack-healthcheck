# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class Karafka < Base
        def initialize(name, optional: false, &resolve_admin)
          raise ArgumentError, "a Karafka admin resolver block is required" unless resolve_admin

          super(name, Rack::Healthcheck::Type::MESSAGING, optional, nil)
          @resolve_admin = resolve_admin
        end

        private

        def check
          super do
            metadata = @resolve_admin.call.cluster_info
            raise "Kafka metadata contains no brokers" if metadata.brokers.empty?
          end
        end

        # A metadata failure need not distinguish an unavailable broker from denied access.
        def error_code_for(_error)
          nil
        end
      end
    end
  end
end
