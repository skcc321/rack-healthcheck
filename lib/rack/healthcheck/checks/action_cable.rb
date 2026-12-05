# frozen_string_literal: true

require "json"
require "openssl"
require "socket"
require "timeout"
require "uri"
require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class ActionCable < Base
        PROTOCOL = "actioncable-v1-json"
        RESPONSE_LIMIT = 64 * 1024
        Transport = Struct.new(:url, :io) do
          def write(data)
            io.write(data)
          end
        end

        class InvalidConfig < StandardError; end
        class ConnectionRejected < StandardError; end

        private_constant :PROTOCOL, :RESPONSE_LIMIT, :Transport, :InvalidConfig, :ConnectionRejected

        def initialize(name, config)
          super(name, Type::MESSAGING, config[:optional], config[:url])
          @origin = config[:origin]
          @timeout = config.fetch(:timeout, TIMEOUT)
        end

        private

        def check
          super do
            uri = endpoint
            require "websocket/driver"
            ::Timeout.timeout(@timeout) do
              with_connection(uri) { |io| wait_for_welcome(uri.to_s, io) }
            end
          end
        end

        def endpoint
          uri = URI.parse(url) if url.is_a?(String)
          raise InvalidConfig, "Invalid Action Cable probe configuration" unless valid_url?(uri) && valid_timeout? && valid_origin?

          uri
        rescue URI::InvalidURIError
          raise InvalidConfig, "Invalid Action Cable probe URL", cause: nil
        end

        def valid_url?(uri)
          uri.is_a?(URI::WS) && uri.host && !uri.host.empty? && !uri.userinfo && !uri.fragment && (1..65_535).cover?(uri.port)
        end

        def valid_timeout?
          @timeout.is_a?(Numeric) && @timeout.real? && @timeout.finite? && @timeout.positive?
        end

        def valid_origin?
          @origin.nil? || (@origin.is_a?(String) && @origin.ascii_only? && @origin.match?(/\A[!-~]+\z/))
        end

        def with_connection(uri, &)
          Socket.tcp(uri.hostname, uri.port) do |tcp|
            if uri.scheme == "wss"
              with_tls(tcp, uri.hostname, &)
            else
              yield tcp
            end
          end
        end

        def with_tls(tcp, hostname)
          context = OpenSSL::SSL::SSLContext.new
          context.set_params
          tls = OpenSSL::SSL::SSLSocket.new(tcp, context)
          tls.hostname = hostname
          tls.connect
          yield tls
        ensure
          tls&.close
        end

        def wait_for_welcome(url, io)
          driver = websocket_driver(url, io)
          catch(:action_cable_welcome) do
            driver.on(:message) { |event| throw :action_cable_welcome if welcome_message?(event.data) }
            driver.start
            remaining = RESPONSE_LIMIT
            loop do
              chunk = io.readpartial(4096)
              remaining -= chunk.bytesize
              reject_connection if remaining.negative?
              driver.parse(chunk)
            end
          end
        end

        def websocket_driver(url, io)
          driver = ::WebSocket::Driver.client(Transport.new(url, io), protocols: [PROTOCOL], max_length: RESPONSE_LIMIT)
          driver.set_header("Origin", @origin) if @origin
          driver.on(:open) { reject_connection unless driver.protocol == PROTOCOL }
          driver.on(:error) { reject_connection }
          driver.on(:close) { reject_connection }
          driver
        end

        def welcome_message?(data)
          message = JSON.parse(data)
          reject_connection unless message.is_a?(Hash)
          return false if message["type"] == "ping"
          return true if message["type"] == "welcome"

          reject_connection
        rescue JSON::ParserError, TypeError
          reject_connection
        end

        def reject_connection
          raise ConnectionRejected, "Action Cable connection not accepted"
        end

        def error_code_for(error)
          classify_error(error, misconfigured: [InvalidConfig], withhold: [ConnectionRejected, EOFError, OpenSSL::SSL::SSLError])
        end
      end
    end
  end
end
