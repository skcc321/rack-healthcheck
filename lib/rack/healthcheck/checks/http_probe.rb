# frozen_string_literal: true

require "net/http"

module Rack
  module Healthcheck
    module Checks
      # Request transport for the explicit HTTP check. Never retains a response.
      class HTTPProbe
        class InvalidResponse < StandardError; end

        def self.valid_status?(code)
          code.is_a?(Integer) && (100..599).cover?(code)
        end

        def initialize(url, request)
          @request = request
          @uri = parse_url(url) unless request
        end

        def call(&)
          return callable_response(&) if @request

          native_response(&)
        end

        private

        def parse_url(url)
          uri = URI.parse(url) if url.is_a?(String)
          raise URI::InvalidURIError unless supported?(uri)

          uri
        rescue URI::Error
          raise ArgumentError, "url must be an absolute HTTP or HTTPS URL without credentials or fragment", cause: nil
        end

        def supported?(uri)
          uri.is_a?(URI::HTTP) && !uri.hostname.to_s.empty? && !uri.userinfo && !uri.fragment && (1..65_535).cover?(uri.port)
        end

        def callable_response
          response = @request.call
          raise InvalidResponse unless response.is_a?(Array) && response.length == 2

          code, body = response
          raise InvalidResponse unless self.class.valid_status?(code) && (body.nil? || body.is_a?(String))

          yield code
          body
        end

        def client
          client = Net::HTTP.new(@uri.hostname, @uri.port, nil)
          client.use_ssl = @uri.scheme == "https"
          client.max_retries = 0
          client.ignore_eof = false
          client.open_timeout = client.read_timeout = client.write_timeout = Base::TIMEOUT
          client
        end

        def native_response
          body = nil
          client.request_get(@uri.request_uri) do |response|
            code = response.code.to_i
            raise InvalidResponse unless self.class.valid_status?(code)

            if yield code
              body = response.read_body
            else
              response.read_body { nil } # Consume the response without buffering its body.
            end
          end
          body
        end
      end
      private_constant :HTTPProbe
    end
  end
end
