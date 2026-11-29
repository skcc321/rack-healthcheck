# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/checks/http_probe"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class HTTP < Base
        ERROR_CODES = %w[unexpected_status body_assertion_failed timeout transport_error invalid_response].freeze

        def self.valid_status?(code)
          HTTPProbe.valid_status?(code)
        end

        def initialize(name, url: nil, optional: false, expected_status: 200..299, body_assertion: nil, &request)
          raise ArgumentError, "Specify exactly one of url or a request block" if url.nil? == request.nil?
          raise ArgumentError, "body_assertion must respond to call" unless body_assertion.nil? || body_assertion.respond_to?(:call)

          super(name, Type::EXTERNAL_SERVICE, optional, nil)
          @expected_status = status_range(expected_status)
          @body_assertion = body_assertion
          @probe = HTTPProbe.new(url, request)
        end

        def http_result
          { http_status: @http_status, error_code: @error_code }.compact
        end

        private

        def status_range(policy)
          policy = policy..policy if policy.is_a?(Integer)
          if policy.is_a?(Range) && [policy.begin, policy.end].all? { |bound| HTTPProbe.valid_status?(bound) } &&
             policy.cover?(policy.begin)
            return policy
          end

          raise ArgumentError, "expected_status must be a status code or a nonempty range of HTTP status codes"
        end

        def check
          @http_status = nil
          @error_code = probe_error
          @status = @error_code.nil?
        end

        def probe_error
          body = @probe.call do |code|
            @http_status = code
            @body_assertion && @expected_status.cover?(code)
          end
          policy_error(body)
        rescue HTTPProbe::InvalidResponse
          "invalid_response"
        rescue Timeout::Error, Errno::ETIMEDOUT
          "timeout"
        rescue StandardError, NotImplementedError
          "transport_error"
        end

        def policy_error(body)
          return "unexpected_status" unless @expected_status.cover?(@http_status)
          return "body_assertion_failed" if @body_assertion && !@body_assertion.call(body)

          nil
        rescue StandardError, NotImplementedError
          "body_assertion_failed"
        end
      end
    end
  end
end
