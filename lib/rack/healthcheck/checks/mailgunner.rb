# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class Mailgunner < Base
        # Raised when the client cannot be built from the configuration (no API key), so that only this failure
        # counts as misconfiguration.
        class ConfigurationError < StandardError; end
        private_constant :ConfigurationError

        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol,String>] Hash with configs
        # @param optional [Boolean] Flag used to inform if this service is optional
        # @example
        # name = Mailgunner
        # config = {
        #   :domain,
        #   :api_key
        # }
        def initialize(name, config = {})
          super(name, Rack::Healthcheck::Type::EXTERNAL_SERVICE, config[:optional], config[:url])
          @config = config
        end

        private

        def check
          super do
            # Loaded here, not at file load: a missing gem is then a LoadError (misconfigured), not a NameError.
            require "mailgunner"
            build_client.get_domains
          end
        end

        # Client.new falls back to MAILGUN_API_KEY when no key is given, and the gem's config raises KeyError if that
        # variable is unset. Only that KeyError is a misconfiguration; any other KeyError is not recognised.
        def build_client
          ::Mailgunner::Client.new(domain: config[:domain], api_key: config[:api_key])
        rescue KeyError => e
          raise unless api_key_error?(e)

          raise ConfigurationError, e.message
        end

        # KeyError#key itself raises ArgumentError for an error that was built without a key.
        def api_key_error?(error)
          error.key == "MAILGUN_API_KEY"
        rescue ArgumentError
          false
        end

        # The gem uses Net::HTTP, so timeouts and socket errors arrive raw and the built-in classification covers them;
        # TLS failures are added as connection errors (DNS and TLS are deliberately not reported separately). The gem
        # turns every non-2xx response into a Mailgunner::Error without a cause (401 AuthenticationError, other 4xx
        # ClientError, 5xx ServerError). All of them are withheld, so a rejected API key, a missing permission and any
        # other HTTP answer publish no code. A proxy that refuses the CONNECT request raises a Net::HTTPExceptions
        # error under the connection failure, which is withheld too.
        def error_code_for(error)
          classify_error(error,
                         connection_error: [OpenSSL::SSL::SSLError],
                         misconfigured: [ConfigurationError],
                         withhold: [::Mailgunner::Error, ::Net::HTTPExceptions])
        end
      end
    end
  end
end
