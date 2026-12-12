# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class Memcached < Base
        TCP_ENDPOINT = /\A[a-z0-9][a-z0-9.-]*:([1-9][0-9]{0,4})\z/i
        VERSION_TOKEN = /\A[0-9]+(?:\.[0-9]+)+(?:[-+_][0-9A-Za-z.+_-]+)?\z/
        class ConfigurationError < StandardError; end
        class IncompleteReply < StandardError; end
        class ProbeFailure < StandardError; end
        private_constant :TCP_ENDPOINT, :VERSION_TOKEN, :ConfigurationError, :IncompleteReply, :ProbeFailure

        def initialize(name, servers:, optional: false)
          super(name, Type::CACHE, optional, nil)
          @servers = servers.map { |server| server.is_a?(String) ? server.dup.freeze : server }.freeze if servers.is_a?(Array)
        end

        private

        def check
          super do
            validate_servers
            load_dalli
            raise IncompleteReply, "Incomplete Memcached version replies" unless complete?(versions)
          end
        end

        # Use only endpoint spellings that map directly to Dalli's public version hash keys.
        def validate_servers
          return if @servers && !@servers.empty? && @servers.uniq == @servers && @servers.all? { |server| tcp_endpoint?(server) }

          raise ConfigurationError, "Expected a nonempty list of distinct Memcached host:port endpoints"
        end

        def tcp_endpoint?(server)
          return false unless server.is_a?(String) && server.ascii_only?

          match = TCP_ENDPOINT.match(server)
          match && match[1].to_i <= 65_535
        end

        def load_dalli
          require "dalli"
        rescue LoadError
          raise ConfigurationError, "Could not load the dalli gem"
        rescue StandardError
          raise StandardError, "Could not initialize the dalli gem"
        end

        def complete?(replies)
          return false unless replies.is_a?(Hash) && replies.size == @servers.size

          @servers.all? do |server|
            version = replies[server]
            replies.key?(server) && version.is_a?(String) && VERSION_TOKEN.match?(version)
          end
        end

        def probe_versions
          # VERSION does not deserialize values. Do not opt the probe into Dalli's default Marshal serializer.
          client = ::Dalli::Client.new(@servers, serializer: ::Dalli::JSONSerializer)
          client.with_deadline(1, &:version)
        ensure
          client&.close
        end

        # Do not infer a cause from incomplete replies or apply Base's generic network classification.
        def error_code_for(error)
          return :misconfigured if error.is_a?(ConfigurationError)
          return unless error.is_a?(ProbeFailure) && defined?(::Dalli::DeadlineExceededError)

          :timeout if error.cause.is_a?(::Dalli::DeadlineExceededError)
        end

        def versions
          probe_versions
        rescue StandardError
          raise ProbeFailure, "Memcached version probe failed"
        end
      end
    end
  end
end
