# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class ActiveRecord < Base
        class ConfigurationError < ArgumentError; end

        # Classes that must publish no code, even when a connection error wraps them.
        # ActiveRecord raises DatabaseConnectionError both for rejected credentials (username_error) and for an
        # unreachable host (hostname_error), and its PostgreSQL adapter chooses between its errors by searching the
        # driver's message. PG::ConnectionBad is also the only class for a refused connection, a rejected password
        # and an unknown database. These cannot be told apart without reading messages, so none of them gets a code.
        # Permission failures get none either: SQLITE_CANTOPEN covers an unreadable file as well as a bad path, and
        # the SQLite adapter reports EACCES or EPERM on the database directory as NoDatabaseError.
        WITHHELD = %w[
          ActiveRecord::DatabaseConnectionError PG::ConnectionBad PG::InvalidPassword PG::InsufficientPrivilege
          PG::InvalidAuthorizationSpecification SQLite3::PermissionException SQLite3::AuthorizationException
          SQLite3::CantOpenException Errno::EACCES Errno::EPERM
        ].freeze
        # A missing adapter, pool (role or shard) or database is a problem with the setup.
        MISCONFIGURED = %w[
          ActiveRecord::AdapterNotSpecified ActiveRecord::AdapterNotFound ActiveRecord::ConnectionNotDefined
          ActiveRecord::NoDatabaseError
        ].freeze
        # Pool check-out, statement and lock timeouts, and the drivers' own timeout errors.
        TIMEOUTS = %w[
          ActiveRecord::ConnectionTimeoutError ActiveRecord::StatementTimeout ActiveRecord::QueryCanceled
          ActiveRecord::AdapterTimeout ActiveRecord::LockWaitTimeout Mysql2::Error::TimeoutError
          SQLite3::BusyException
        ].freeze
        # The network connection failed. A plain ConnectionNotEstablished is not listed: the PostgreSQL adapter
        # raises it for any connect failure, rejected credentials included. Mysql2::Error::ConnectionError is not
        # listed either: mysql2 also raises it for access denied (errno 1044, 1045).
        CONNECTION_FAILURES = %w[ActiveRecord::ConnectionFailed].freeze
        private_constant :ConfigurationError, :WITHHELD, :MISCONFIGURED, :TIMEOUTS, :CONNECTION_FAILURES

        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol, Object>] Hash with optional configs
        # @example
        # name = Database
        # config {
        #   optional: false,
        #   connection_class: ReportingRecord,
        #   connected_to: { role: :reading }
        # }
        def initialize(name, config = {})
          super(name, Rack::Healthcheck::Type::DATABASE, config[:optional], config[:url])
          @config = config
        end

        private

        def check
          super do
            # Loaded here, not at file load: a missing gem is then a LoadError (misconfigured), not a NameError.
            require "active_record"
            connection_class = configured_connection_class
            query = proc do
              connection_class.with_connection do |connection|
                connection.select_value("SELECT 1 + 1")
              end
            end

            if config.key?(:connected_to)
              in_connection_scope(connection_class, &query)
            else
              query.call
            end
          end
        end

        def configured_connection_class
          base = ::ActiveRecord::Base
          selected = config.fetch(:connection_class, base)
          case selected
          when Class
            return selected if base.equal?(selected) || (selected < base && selected.abstract_class?)
          end

          raise ConfigurationError, "connection_class must be ActiveRecord::Base or an abstract ActiveRecord model"
        end

        def in_connection_scope(connection_class)
          entered = false
          connection_class.connected_to(**config[:connected_to]) do
            entered = true
            yield
          end
        rescue NotImplementedError
          # AR uses this for an abstract class that cannot switch roles, not for missing pools.
          raise if entered || ::ActiveRecord::Base.equal?(connection_class)

          raise ConfigurationError, "connection_class does not support connected_to"
        end

        # The adapter wraps the driver's error (PG, Mysql2, SQLite3) as the cause of its own, and the cause walk sees
        # both. The driver gems are optional, so only the classes that are loaded take part. A rejected login or a
        # permission failure publishes no code; see WITHHELD for the connection errors that cannot be told apart.
        def error_code_for(error)
          classify_error(error,
                         timeout: loaded(TIMEOUTS), connection_error: loaded(CONNECTION_FAILURES),
                         misconfigured: [ConfigurationError, *loaded(MISCONFIGURED)], withhold: loaded(WITHHELD))
        end

        def loaded(names)
          names.filter_map { |name| Object.const_get(name) if Object.const_defined?(name) }
        end
      end
    end
  end
end
