# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class MongoDB < Base
        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol, Object>] Hash with optional configs
        # @example
        # name = Database
        # config {
        #   optional: false,
        #   name: :analytics, # Mongoid client name; defaults to :default
        #   url: "mymongodb.com"
        # }
        def initialize(name, config = {})
          super(name, Rack::Healthcheck::Type::DATABASE, config[:optional], config[:url])
          @config = config
        end

        private

        def check
          super do
            # Loaded here, not at file load: a missing gem is then a LoadError (misconfigured), not a NameError.
            require "mongoid"
            Mongoid.client(config[:name] || :default).command(dbStats: 1)
          end
        end

        # The driver reports every way of not reaching a server (refused, unresolvable, silent, not MongoDB) as
        # NoServerAvailable without a cause, so those cannot be told apart and are all connection errors; a
        # mongodb+srv:// name that does not resolve is NoSRVRecords. Only a timeout after the connection was made
        # (socket timeout, pool check-out) is reported as a timeout.
        # A rejected login publishes no code: Unauthorized and the other credential failures are withheld, so a
        # connection error that wraps one cannot hide it. Mongo::Error::AuthError itself is not withheld, because
        # its subclass InvalidConfiguration (an unknown auth mechanism) is a misconfiguration. A server that
        # refuses a command (OperationFailure, for example code 13) is not mapped and publishes no code.
        def error_code_for(error)
          classify_error(error,
                         timeout: [::Mongo::Error::TimeoutError],
                         connection_error: [::Mongo::Error::NoServerAvailable, ::Mongo::Error::NoSRVRecords,
                                            ::Mongo::Error::SocketError, ::Mongo::Error::ConnectionPerished],
                         misconfigured: [::Mongo::Error::InvalidURI, ::Mongo::Error::InvalidAddress,
                                         ::Mongo::Error::InvalidConfigOption, ::Mongo::Auth::InvalidConfiguration,
                                         ::Mongo::Error::MissingPassword, ::Mongoid::Errors::NoClientConfig,
                                         ::Mongoid::Errors::NoClientsConfig, ::Mongoid::Errors::NoDefaultClient],
                         withhold: [::Mongo::Auth::Unauthorized, ::Mongo::Error::CredentialCheckError,
                                    ::Mongo::Error::InvalidServerAuthResponse])
        end
      end
    end
  end
end
