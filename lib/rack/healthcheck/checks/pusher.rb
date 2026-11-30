# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class Pusher < Base
        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol,String>] Hash with configs
        # @param optional [Boolean] Flag used to inform if this service is optional
        # @example
        # name = Pusher
        # config = {
        #   :app_id,
        #   :key,
        #   :secret,
        #   :cluster
        # }
        def initialize(name, config = {})
          super(name, Rack::Healthcheck::Type::EXTERNAL_SERVICE, config[:optional], config[:url])
          @config = config
        end

        private

        def check
          super do
            # Loaded here, not at file load: a missing gem is then a LoadError (misconfigured), not a NameError.
            require "pusher"
            require "httpclient" # pusher loads it lazily, but error_code_for needs its error classes
            pusher = ::Pusher::Client.new(
              app_id: config[:app_id],
              key: config[:key],
              secret: config[:secret],
              cluster: config[:cluster],
              use_tls: true
            )
            pusher.get("/channels")
          end
        end

        # pusher 2.1 wraps connection failures (refused, DNS, HTTPClient timeouts) in Pusher::HTTPError, which has the
        # original as its cause, so the cause walk sees them. httpclient's timeouts are RuntimeErrors, not
        # Timeout::Error, and TLS failures and a dropped keep-alive connection are raised unwrapped; all are added
        # here. Missing app_id, key or secret raise Pusher::ConfigurationError and a malformed cluster raises
        # URI::Error. A rejected key or signature (HTTP 401) is withheld: it publishes no code. Every other HTTP
        # status (400, 403, 404, 5xx) is a plain Pusher::Error and is not mapped, so it publishes no code either.
        def error_code_for(error)
          classify_error(error,
                         timeout: [::HTTPClient::TimeoutError],
                         connection_error: [::OpenSSL::SSL::SSLError, ::HTTPClient::KeepAliveDisconnected],
                         misconfigured: [::Pusher::ConfigurationError, ::URI::Error],
                         withhold: [::Pusher::AuthenticationError])
        end
      end
    end
  end
end
