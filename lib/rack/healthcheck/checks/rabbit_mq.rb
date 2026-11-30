# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class RabbitMQ < Base
        # Raised for options that Bunny.new rejects, so that only those failures count as misconfiguration.
        class ConfigurationError < StandardError; end
        private_constant :ConfigurationError

        # Raised when Bunny#start returns without an open connection. With automatically_recover: false Bunny does
        # not raise when the broker refuses the virtual host (it does not exist, or the user has no access to it): it
        # closes the connection. A connection lost between start and the check looks the same, so the cause is not
        # certain. It is deliberately not classified, so the failure publishes no error code.
        class ConnectionNotOpen < StandardError; end
        private_constant :ConnectionNotOpen
        MESSAGE = "RabbitMQ connection is not open after start " \
                  "(for example, the virtual host is missing or access was refused)"
        private_constant :MESSAGE

        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol,Object>] Hash with configs
        # @example
        # name = RabbitMQ
        # config = {
        #   hosts: [localhost],
        #   port: 5672,
        #   user: guest,
        #   pass: guest,
        #   optional: true
        # }
        def initialize(name, config)
          super(name, Rack::Healthcheck::Type::MESSAGING, config[:optional], config[:hosts])
          @config = config
        end

        private

        def check
          super do
            # Loaded here, not at file load: a missing gem is then a LoadError (misconfigured), not a NameError.
            require "bunny"
            connection = build_connection
            connection.start
            opened = connection.open?
            connection.close
            raise ConnectionNotOpen, MESSAGE unless opened
          end
        end

        def build_connection
          Bunny.new(config)
        rescue ArgumentError => e
          raise ConfigurationError, e.message
        end

        # Bunny has its own hierarchy and does not always wrap the socket error in a Bunny error: a server that
        # accepts the connection and never answers ends as AMQ::Protocol::EmptyResponseError, and a server that does
        # not speak AMQP as AMQ::Protocol::FrameTypeError. Both, and TLS handshake failures, are connection errors
        # (TLS is not reported separately). A rejected login (unknown user or wrong password) publishes no code:
        # Bunny raises it directly as AuthenticationFailureError, and the withhold: list also covers a client that
        # wraps it in a connection error. A TLS certificate or key that cannot be read is a misconfiguration.
        def error_code_for(error)
          classify_error(error,
                         connection_error: [::Bunny::TCPConnectionFailed, ::Bunny::NetworkFailure, ::Bunny::HostListDepleted,
                                            ::Bunny::ConnectionForced, ::AMQ::Protocol::EmptyResponseError,
                                            ::AMQ::Protocol::FrameTypeError, ::OpenSSL::SSL::SSLError],
                         misconfigured: [ConfigurationError, ::Bunny::MissingTLSCertificateFile, ::Bunny::MissingTLSKeyFile,
                                         ::OpenSSL::X509::CertificateError, ::OpenSSL::PKey::PKeyError],
                         withhold: [::Bunny::PossibleAuthenticationFailureError, ::Bunny::NotAllowedError,
                                    ::Bunny::AccessRefused])
        end
      end
    end
  end
end
