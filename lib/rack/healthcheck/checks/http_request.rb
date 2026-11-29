# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"
require "uri"
require "net/http"

module Rack
  module Healthcheck
    module Checks
      class HTTPRequest < Base
        class InvalidURL < RuntimeError; end

        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol, Object>] Hash with configs
        # @example
        # name = Ceph or Another system
        # config = {
        #   url: localhost,
        #   service_type: "INTERNAL_SERVICE",
        #   expected_result: "LIVE",
        #   optional: true
        # }
        # @see Rack::Healthcheck::Type
        def initialize(name, config)
          raise InvalidURL, "Expected :url to be a http or https endpoint" unless config[:url].to_s.match?(%r{\Ahttps?://})

          super(name, config[:service_type], config[:optional], config[:url])
          @config = config
        end

        # The final upstream status, or why the request failed without a response.
        def public_diagnostics
          return { http_status: @http_status } if @http_status
          return { error_code: @error_code } if @error_code

          {}
        end

        private

        def check
          @http_status = nil
          @error_code = nil
          super do
            response = fetch_body
            if config[:expected_result].is_a?(Regexp)
              config[:expected_result].match(response)
            else
              response == config[:expected_result]
            end || raise("Response body does not match: #{response} <> #{config[:expected_result]}")
          end
        end

        def fetch_body
          http_get(url) { |upstream| @http_status = upstream.code.to_i }
        rescue Timeout::Error, IO::TimeoutError, Errno::ETIMEDOUT
          @error_code = :timeout
          raise
        rescue SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError
          @error_code = :connection_error
          raise
        end
      end
    end
  end
end
