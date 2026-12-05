# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class Flightaware < Base
        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol,String>] Hash with configs
        # @param optional [Boolean] Flag used to inform if this service is optional
        # @example
        # name = Chewy
        # config = {
        #   :index,
        #   :url
        # }
        def initialize(name, config = {})
          super(name, Rack::Healthcheck::Type::EXTERNAL_SERVICE, config[:optional], config[:url])
          @config = config
        end

        private

        def check
          super do
            # Keep explicit loading: auto-loading this retired SDK would start sending credentials to its HTTP URL
            # for configurations that previously made no request.
            raise LoadError, "FlightXML2RESTDriver is not loaded" unless defined?(::FlightXML2REST)

            client = FlightXML2REST.new(
              config[:user],
              config[:api_key]
            )
            client.AirportInfo(AirportInfoRequest.new("PRG"))
          end
        end

        def error_code_for(error)
          # HTTP 408 is not a transport timeout, even though rest-client derives its timeout classes from it.
          # Net::HTTP can raise its own status errors when an HTTPS proxy rejects CONNECT.
          classify_error(error,
                         timeout: [::RestClient::Exceptions::Timeout],
                         connection_error: [::OpenSSL::SSL::SSLError, ::RestClient::ServerBrokeConnection],
                         withhold: [::RestClient::Unauthorized, ::RestClient::Forbidden, ::Net::HTTPExceptions])
        end
      end
    end
  end
end
