# frozen_string_literal: true

module Rack
  module Healthcheck
    module Checks
      class Base
        TIMEOUT = 5

        class InvalidType < RuntimeError; end

        attr_accessor :name, :optional, :url
        attr_reader :type, :status, :elapsed_time, :details

        def initialize(name, type, optional, url)
          unless Rack::Healthcheck::Type::ALL.include?(type)
            raise InvalidType, "Type must be one of these options #{Rack::Healthcheck::Type::ALL.join(', ')}"
          end

          @name = name
          @optional = optional || false
          @url = url
          @type = type
          @details = nil
        end

        def run
          start = Time.now
          check
          @elapsed_time = Time.now - start
        end

        def to_hash
          {
            name: name,
            type: type,
            status: status,
            optional: optional,
            time: elapsed_time,
            url: sanitized_url,
            details: details
          }.compact
        end

        # Facts about the last run that a check offers for the detailed report. The consumer validates them.
        def public_diagnostics
          {}
        end

        def keep_in_pool?
          (!optional && status == true) || optional
        end

        private

        def sanitized_url
          return unless url
          return url.map { |u| sanitize(u) } if url.is_a?(Array)

          sanitize(url)
        end

        def sanitize(value)
          r = %r{://(.*:.*)@} # ://(usernam:password)@ regexp
          value.to_s.gsub(r) { |m| m.gsub(Regexp.last_match(1), "[FILTERED CREDENTIALS]") }
        end

        def check
          @details = nil
          yield
          @status = true
        rescue StandardError => e
          @details = e.message.split("\n").first
          @status = false
        end

        def http_get(url, limit = 3, &observe_response)
          raise ArgumentError, "too many HTTP redirects" if limit.zero?

          response = request_http(url)
          case response
          when Net::HTTPRedirection
            http_get(redirect_target(url, response), limit - 1, &observe_response)
          else
            observe_response&.call(response)
            response.is_a?(Net::HTTPSuccess) ? response.body : response.value
          end
        end

        def request_http(url)
          uri = URI.parse(url)
          request = Net::HTTP::Get.new(uri)

          options = {
            use_ssl: uri.scheme == "https",
            open_timeout: TIMEOUT,
            read_timeout: TIMEOUT
          }

          # setting both OpenTimeout and ReadTimeout
          Net::HTTP.start(uri.host, uri.port, options) do |http|
            http.request(request)
          end
        end

        def redirect_target(url, response)
          URI.join(url, response["location"]).to_s
        end
      end
    end
  end
end
