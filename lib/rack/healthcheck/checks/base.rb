# frozen_string_literal: true

require "rack/healthcheck/checks/error_code"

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
          @error_code ? { error_code: @error_code } : {}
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
          @error_code = nil
          yield
          @status = true
        rescue StandardError, LoadError => e
          @status = false
          @details = e.message.split("\n").first
          @error_code = safe_error_code_for(e)
        end

        # What a failure means, as one of ErrorCode::CODES or nil. The default knows only Ruby's own network
        # failures and LoadError; a check overrides it to add what its client's exceptions mean.
        def error_code_for(error)
          classify_error(error)
        end

        # Classification must never replace the failure it describes. If a check's own hook fails (for example its
        # client library is not loaded), fall back to what Ruby alone can tell.
        def safe_error_code_for(error)
          error_code_for(error)
        rescue StandardError, LoadError
          begin
            ErrorCode.classify(error)
          rescue StandardError
            nil
          end
        end

        # Helper for #error_code_for: pass the classes of this check's client under timeout:, connection_error: or
        # misconfigured:, and under withhold: the classes (for example authentication failures) that must publish no
        # code even when wrapped in a connection error. See ErrorCode.classify.
        def classify_error(error, **client_classes)
          ErrorCode.classify(error, **client_classes)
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
