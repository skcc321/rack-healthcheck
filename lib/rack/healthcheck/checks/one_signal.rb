# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class OneSignal < Base
        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol,String>] Hash with configs
        # @param optional [Boolean] Flag used to inform if this service is optional
        # @example
        # name = OneSignal
        # config = {
        #   app_id: "one signal app id",
        # }
        def initialize(name, config)
          super(name, Rack::Healthcheck::Type::EXTERNAL_SERVICE, config[:optional], config[:url])
          @config = config
        end

        private

        def check
          super do
            # A missing gem is then a LoadError (misconfigured), not a NameError. An application's own
            # OneSignal::App is used as it is.
            require "one_signal" unless defined?(::OneSignal::App)
            ::OneSignal::App.get(id: config[:app_id])
          end
        end

        # The one_signal gem (OneSignal::App.get) uses Net::HTTP and raises its errors as they are, with no wrapper:
        # an HTTP answer other than 200 is a OneSignalError (that includes a rejected key, a missing permission, a
        # throttled or failing server, and the redirect or 204 answers). It is withheld, as is anything that can
        # follow a status line (a timeout while reading, a reset, a truncated or malformed answer): the exception
        # does not say whether the server had answered 401/403 first. A proxy that refuses the CONNECT request
        # (a Net::HTTPExceptions error, such as a 407) matches no rule either. What remains is a failure before any
        # answer: a refused, unreachable or unresolvable host, and a connect timeout (Net::OpenTimeout, a
        # Timeout::Error that ErrorCode already knows). An app ID that cannot be put into the request URI is a
        # misconfiguration; a missing or wrong API key is not detectable, because the server answers it with an HTTP
        # status. Known limit: Net::HTTP retries a GET once after a connection broke mid-response, and an error
        # raised by the retry does not link back to the first failure, so the retry's own failure decides the code:
        # a server that cuts off its own 403 and then refuses connections is reported as connection_error. Without
        # the gem (an application's own OneSignal::App), the constants below cannot be resolved and the default
        # rules of Base apply.
        def error_code_for(error)
          classify_error(error,
                         misconfigured: [::URI::InvalidURIError],
                         withhold: [::OneSignal::OneSignalError, ::Net::ReadTimeout, ::Net::WriteTimeout,
                                    ::EOFError, ::Errno::ECONNRESET, ::Errno::EPIPE, ::Errno::ECONNABORTED])
        end
      end
    end
  end
end
