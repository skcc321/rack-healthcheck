# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"
require "uri"

module Rack
  module Healthcheck
    module Checks
      class Sequel < Base
        # Invalid connection options rather than a failure talking to the database. Sequel can raise an
        # unclassified Sequel::Error or NoMethodError for invalid url input.
        class ConfigurationError < StandardError; end
        # PG::ConnectionBad is the one class the pg driver raises for every connect failure: a refused connection,
        # an unresolvable host, a rejected password, an unknown role or database, a bad sslmode. It has no cause
        # and no SQLSTATE, so these cannot be told apart without reading the message, and a rejected login must
        # publish no code. It is therefore withheld, and a stopped server publishes no code either.
        WITHHELD = %w[PG::ConnectionBad PG::InsufficientPrivilege PG::InvalidAuthorizationSpecification].freeze
        # Pool check-out timeouts, and a statement cancelled by the server's statement_timeout.
        TIMEOUTS = %w[Sequel::PoolTimeout PG::QueryCanceled].freeze
        # A closed connection whose driver error is not withheld (the socket was reset, or the send failed).
        # PG::ConnectionBad under a DatabaseDisconnectError is withheld, see above.
        CONNECTION_FAILURES = %w[Sequel::DatabaseDisconnectError].freeze
        # A url that cannot be parsed, or names an adapter Sequel cannot load.
        MISCONFIGURED = %w[URI::InvalidURIError Sequel::AdapterNotFound].freeze
        # The keys with which an options Hash names its adapter (Sequel reads these three).
        ADAPTER_KEYS = [:adapter, "adapter", :adapter_class].freeze
        # The detailed endpoint runs checks on worker threads; accept only known concurrent pool types.
        CONCURRENT_POOLS = %i[threaded sharded_threaded timed_queue sharded_timed_queue].freeze
        private_constant :ConfigurationError, :WITHHELD, :TIMEOUTS, :CONNECTION_FAILURES, :MISCONFIGURED, :ADAPTER_KEYS,
                         :CONCURRENT_POOLS

        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol, Object>] Connection :url or app-owned :client, plus :optional
        # @example
        # name = Database
        # config {
        #   optional: false,
        #   url: "postgres://user:password@mydatabase.com/app",
        # }
        def initialize(name, config = {})
          super(name, Rack::Healthcheck::Type::DATABASE, config[:optional], config[:url])
          @config = config
        end

        private

        def check
          super do
            # Loaded here, not at file load: a missing gem is then a LoadError (misconfigured), not a NameError.
            require "sequel"
            with_database { |db| db.get("1 + 1") }
          end
        end

        def with_database(&)
          client = config.fetch(:client, nil)
          url = config[:url]
          if client.nil?
            validate_connection!(url)
            ::Sequel.connect(url, &)
          else
            raise ConfigurationError, "client and url are mutually exclusive" unless url.nil?

            yield borrowed_database(client)
          end
        end

        def borrowed_database(client)
          case client
          when ::Sequel::Database
            return client if CONCURRENT_POOLS.include?(client.pool.pool_type)

            raise ConfigurationError, "client must use a concurrent Sequel connection pool"
          else
            raise ConfigurationError, "client must be a Sequel::Database"
          end
        end

        # Sequel wraps the driver's error as the cause of its own (DatabaseConnectionError, DatabaseError), and the
        # cause walk sees both. Sequel::DatabaseConnectionError itself is not mapped: it also wraps rejected logins.
        # The driver gems are optional, so only the classes that are loaded take part. A rejected login or a
        # permission failure publishes no code; see WITHHELD for the connect errors that cannot be told apart.
        def error_code_for(error)
          classify_error(error,
                         timeout: loaded(TIMEOUTS), connection_error: loaded(CONNECTION_FAILURES),
                         misconfigured: [ConfigurationError, *loaded(MISCONFIGURED)], withhold: loaded(WITHHELD))
        end

        # Sequel.connect takes a connection string or an options Hash that names an adapter. Anything else, an empty
        # value or a string without a scheme ("mydatabase.com") makes Sequel raise an error that says nothing about the
        # cause. JDBC strings ("jdbc:...") are not URIs and Sequel does not parse them, so they are not parsed here.
        def validate_connection!(url)
          valid = case url
                  when ::String then connection_string?(url)
                  when ::Hash then ADAPTER_KEYS.any? { |key| url[key] }
                  else false
                  end
          return if valid

          raise ConfigurationError, "url must be a connection string with a scheme or an options Hash with an adapter"
        end

        def connection_string?(url)
          return false if url.strip.empty?
          return true if url.start_with?("jdbc:")

          !URI.parse(url).scheme.nil?
        end

        def loaded(names)
          names.filter_map { |name| Object.const_get(name) if Object.const_defined?(name) }
        end
      end
    end
  end
end
