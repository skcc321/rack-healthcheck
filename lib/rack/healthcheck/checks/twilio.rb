# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class Twilio < Base
        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol,String>] Hash with configs
        # @param optional [Boolean] Flag used to inform if this service is optional
        # @example
        # name = Twilio
        # config = {
        #   :account_sid,
        #   :auth_token
        # }
        def initialize(name, config = {})
          super(name, Rack::Healthcheck::Type::EXTERNAL_SERVICE, config[:optional], config[:url])
          @config = config
        end

        private

        def check
          super do
            # Loaded here, not at file load: a missing gem is then a LoadError (misconfigured), not a NameError.
            require "twilio-ruby"
            client = ::Twilio::REST::Client.new config[:account_sid], config[:auth_token]
            client.messages.list(limit: 1)
          end
        end

        # twilio-ruby reports a network failure as a bare Twilio::REST::TwilioError whose cause is the Faraday error
        # (and under that the socket or Net::HTTP error), so only the cause walk can classify it; TwilioError itself
        # is not mapped, because RestError (an HTTP answer) is a subclass. Every HTTP answer other than success,
        # including a rejected login (401) or a missing permission (403), is a RestError: it is withheld, so the
        # check publishes no code for it. A proxy that refuses the CONNECT request (407, 403) is the same kind of
        # failure, but Net::HTTP raises it as Net::HTTPClientException under a Faraday::ConnectionFailed, so that class
        # is withheld too. An account SID that cannot be put into the request URL raises
        # URI::InvalidURIError, which is a misconfiguration; a missing token is not detectable, because the client
        # falls back to the global Twilio configuration and the API then answers 401.
        def error_code_for(error)
          classify_error(error,
                         timeout: [::Faraday::TimeoutError],
                         connection_error: [::Faraday::ConnectionFailed, ::Faraday::SSLError],
                         misconfigured: [::URI::InvalidURIError],
                         withhold: [::Twilio::REST::RestError, ::Net::HTTPClientException])
        end
      end
    end
  end
end
