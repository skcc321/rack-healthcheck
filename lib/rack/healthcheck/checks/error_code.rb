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
        #
        # withhold: classes that mean "publish no code". If any link of the chain is one of them the result is nil,
        # even when a wrapper around it would match a rule. A client library can wrap a rejected credential in a
        # connection error; withholding keeps that from being reported as a network problem.
        # @return [Symbol, nil] one of CODES, or nil when the failure is not recognised or is withheld
        def classify(error, timeout: [], connection_error: [], misconfigured: [], withhold: [])
          chain = causal_chain(error)
          return nil if matches?(chain, withhold)

          rules = { timeout: [*TIMEOUTS, *timeout], connection_error: [*CONNECTION_FAILURES, *connection_error],
                    misconfigured: [LoadError, *misconfigured] }
          chain.each do |failure|
            rules.each { |code, classes| return code if classes.any? { |klass| failure.is_a?(klass) } }
          end
          nil
        end

        def matches?(chain, classes)
          chain.any? { |failure| classes.any? { |klass| failure.is_a?(klass) } }
        end
        private_class_method :matches?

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
