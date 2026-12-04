# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class Elasticsearch < Base
        # Raised for a URL or option that Elasticsearch::Client.new rejects, so that only those failures count as
        # misconfiguration.
        class ConfigurationError < StandardError; end
        private_constant :ConfigurationError

        attr_reader :options

        # @param name [String]
        # @param config [Hash<Symbol,String>] Hash with configs
        # @param optional [Boolean] Flag used to inform if this service is optional
        # @example
        # name = Elasticsearch
        # config = {
        #   :url,
        #   :optional
        # }
        def initialize(name, config = {})
          super(name, Rack::Healthcheck::Type::DATABASE, config[:optional], config[:url])
          @options = config[:options]
        end

        private

        def check
          super do
            # Loaded here, not at file load: a missing gem is then a LoadError (misconfigured), not a NameError.
            require "elasticsearch"
            client = build_client
            client.cluster.health
          end
        end

        def build_client
          ::Elasticsearch::Client.new(url: url, log: true, request_timeout: TIMEOUT)
        rescue ArgumentError, ::URI::Error
          # A fixed message and no cause: the original quotes the rejected URL, which may carry a password.
          raise ConfigurationError, "invalid Elasticsearch client configuration", cause: nil
        end

        # The transport rewraps Faraday errors as a bare Elastic::Transport::Transport::Error with the Faraday error
        # as its cause; the cause walk sees through it. timeout covers connecting as well as waiting for the answer.
        # connection_error covers refused, unresolvable, TLS and non-HTTP answers. Withheld, so that no code is
        # published even when a connection error wraps them: every HTTP status answer (ServerError: 401/403, 404,
        # 5xx), a server that is not Elasticsearch, and an HTTP status that prevents a proxy tunnel from opening.
        # The bare transport error is not matched itself because it also wraps connection failures.
        def error_code_for(error)
          classify_error(error,
                         timeout: [::Faraday::TimeoutError],
                         connection_error: [::Faraday::ConnectionFailed, ::Faraday::SSLError, ::OpenSSL::SSL::SSLError],
                         misconfigured: [ConfigurationError],
                         withhold: [::Elastic::Transport::Transport::ServerError, ::Elasticsearch::UnsupportedProductError,
                                    ::Net::HTTPExceptions])
        end
      end
    end
  end
end
