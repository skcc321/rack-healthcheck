# frozen_string_literal: true

require "socket"
require "timeout"

module Rack
  module Healthcheck
    module Checks
      # Closed vocabulary of failure codes a check may report, and the pure function that maps an exception to one.
      # A check supplies the classes of its own client; this module never reads an exception message.
      module ErrorCode
        CODES = %i[timeout connection_error misconfigured].freeze
        TIMEOUTS = [Timeout::Error, IO::TimeoutError, Errno::ETIMEDOUT].freeze
        # Network-level errno values only: ENOENT, EACCES and similar local failures are not connection errors.
        CONNECTION_FAILURES = [
          SocketError, IOError, Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::ECONNABORTED, Errno::EHOSTUNREACH,
          Errno::EHOSTDOWN, Errno::ENETUNREACH, Errno::ENETDOWN, Errno::EPIPE, Errno::EADDRNOTAVAIL
        ].freeze
        CHAIN_LIMIT = 8

        module_function

        # Walks Exception#cause from the root cause outwards (for chains longer than CHAIN_LIMIT, from the deepest
        # recorded link); the first matching code wins.
        # @return [Symbol, nil] one of CODES, or nil when the failure is not recognised
        def classify(error, timeout: [], connection_error: [], misconfigured: [])
          rules = { timeout: [*TIMEOUTS, *timeout], connection_error: [*CONNECTION_FAILURES, *connection_error],
                    misconfigured: [LoadError, *misconfigured] }
          causal_chain(error).each do |failure|
            rules.each { |code, classes| return code if classes.any? { |klass| failure.is_a?(klass) } }
          end
          nil
        end

        def causal_chain(error)
          chain = []
          while error.is_a?(Exception) && chain.size < CHAIN_LIMIT && chain.none? { |seen| seen.equal?(error) }
            chain << error
            error = error.cause
          end
          chain.reverse
        end
        private_class_method :causal_chain
      end
    end
  end
end
