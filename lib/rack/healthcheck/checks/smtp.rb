# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class Smtp < Base
        class ConfigurationError < StandardError; end
        class ProbeError < StandardError; end
        class DeadlineExceeded < StandardError; end

        SESSION_TIMEOUT = 2 * TIMEOUT
        TRANSPORTS = {
          plain: { tls: false, starttls: false }.freeze,
          starttls: { tls: false, starttls: :always }.freeze,
          tls: { tls: true, starttls: false }.freeze
        }.freeze
        OPTIONS = %i[host port transport helo optional].freeze
        private_constant :ConfigurationError, :ProbeError, :DeadlineExceeded, :SESSION_TIMEOUT, :TRANSPORTS, :OPTIONS

        def initialize(name, config = {})
          @config = (config.is_a?(Hash) ? config.dup : {}).freeze
          super(name, Rack::Healthcheck::Type::EXTERNAL_SERVICE, @config[:optional], nil)
        end

        private

        def check
          super do
            validate_config!
            require "net/smtp"
            client = Net::SMTP.new(
              @config[:host], @config[:port], **TRANSPORTS.fetch(@config[:transport]),
              tls_verify: true, ssl_context_params: { verify_hostname: true }
            )
            client.open_timeout = client.read_timeout = TIMEOUT
            Timeout.timeout(SESSION_TIMEOUT, DeadlineExceeded) { client.start(helo: helo) { nil } }
          rescue StandardError, LoadError
            # Base also records internal details; do not put replies or endpoint values there.
            raise ProbeError, "SMTP probe failed"
          end
        end

        def validate_config!
          host, port, transport = @config.values_at(:host, :port, :transport)
          return if (@config.keys - OPTIONS).empty? && valid_name?(host, /\A[a-z0-9_.:-]+\z/i) &&
                    port.is_a?(Integer) && (1..65_535).cover?(port) && TRANSPORTS.key?(transport) &&
                    valid_name?(helo, /\A[a-z0-9_.-]+\z/i)

          raise ConfigurationError
        end

        def valid_name?(value, pattern)
          value.is_a?(String) && value.ascii_only? && pattern.match?(value)
        end

        def helo
          @config.fetch(:helo, "localhost")
        end

        def error_code_for(error)
          failure = error.cause
          return :misconfigured if failure.is_a?(ConfigurationError) || failure.is_a?(LoadError)
          return :connection_error if failure.is_a?(Errno::ECONNREFUSED)
          return unless @config[:transport] == :plain

          :timeout if read_or_session_timeout?(failure)
        end

        def read_or_session_timeout?(failure)
          failure.is_a?(DeadlineExceeded) || (defined?(Net::ReadTimeout) && failure.is_a?(Net::ReadTimeout))
        end
      end
    end
  end
end
