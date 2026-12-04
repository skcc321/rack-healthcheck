# frozen_string_literal: true

# Builds exceptions the way client libraries raise them: each wrapper has the lower-level error as its cause.
#   chained(Redis::CannotConnectError, RedisClient::CannotConnectError, Errno::ECONNREFUSED)
# An item can also be a ready exception instance, for classes whose constructor needs arguments. The result is
# checked against the requested classes, so a fixture can never silently be something else.
module ErrorChains
  def chained(*items)
    error = items.reverse.reduce(nil) { |inner, item| wrap(build_error(item), inner) }
    expected = items.map { |item| item.is_a?(Exception) ? item.class : item }
    actual = chain_of(error)
    raise ArgumentError, "built #{actual.inspect}, expected #{expected.inspect}" unless actual == expected

    error
  end

  # A Sequel error as Sequel raises it around a driver failure: Sequel::Error#cause answers with the driver's
  # exception (wrapped_exception) first, whether or not Ruby recorded it as the cause. The result is checked like
  # #chained is, so the fixture cannot silently be something else.
  #   sequel_wrapping(Sequel::DatabaseConnectionError, PG::ConnectionBad.new("private context"))
  def sequel_wrapping(sequel_class, driver_error)
    error = build_error(sequel_class)
    error.wrapped_exception = driver_error
    expected = [sequel_class, *chain_of(driver_error)]
    actual = chain_of(error)
    raise ArgumentError, "built #{actual.inspect}, expected #{expected.inspect}" unless actual == expected

    error
  end

  def chain_of(error)
    chain = []
    while error
      chain << error.class
      error = error.cause
    end
    chain
  end

  private

  def wrap(error, inner)
    return error unless inner

    # ScriptError (LoadError) is not a StandardError, and a missing driver is one of the failures to reproduce.
    begin
      raise inner
    rescue StandardError, ScriptError
      begin
        raise error
      rescue StandardError, ScriptError => e
        e
      end
    end
  end

  def build_error(item)
    return item if item.is_a?(Exception)

    item.instance_method(:initialize).arity.zero? ? item.new : item.new("private context")
  end
end

RSpec.configure { |config| config.include ErrorChains }

# Pusher (pusher-http-ruby 2.1.x) only. Pusher::Request#send_sync re-raises httpclient and socket errors as
# Pusher::HTTPError (the original is the cause and error.original_error); everything else reaches the caller as is.
module PusherErrorChains
  # What Pusher::Request#send_sync raises for the given original error class, e.g. HTTPClient::ReceiveTimeoutError.
  def pusher_http_error(original)
    error = chained(Pusher::HTTPError, original)
    error.original_error = error.cause
    error
  end
end

RSpec.configure { |config| config.include PusherErrorChains }

# Twilio-specific fixtures (twilio-ruby 7.13). Everything Twilio-related lives in this module so it merges cleanly
# with the fixtures other checks add to this file.
module TwilioErrorChains
  # The error twilio-ruby raises for an HTTP answer that is not a success: one class for every status, with the
  # status and the API's own error code in the parsed body.
  def twilio_rest_error(status, code = status, message = "Unable to fetch page")
    body = { code: code, message: "api answer", status: status }.to_json
    Twilio::REST::RestError.new(message, Twilio::Response.new(status, body))
  end
end

RSpec.configure { |config| config.include TwilioErrorChains }

# What ActiveRecord raises for the database adapters (PostgreSQL, Mysql2, SQLite3): an ActiveRecord error whose
# #cause is the driver's own error. Built with ErrorChains#chained, so the chain is exactly what is listed here.
#
#   adapter_chain(:postgresql, :refused)  # ActiveRecord::ConnectionNotEstablished <- PG::ConnectionBad
#   adapter_chain_names(:mysql2)          # every scenario modelled for an adapter
#
# Each scenario says whether it is also reproduced against a real database (real_server) and why not otherwise.
# The real ones are in spec/rack/healthcheck/checks/active_record_server_spec.rb (PostgreSQL, started from
# spec/compose.yaml; SQLite3 is an in-process engine and needs no server). The chains here are the shapes
# observed with activerecord 8.1 and pg 1.7 / sqlite3 2.10, and, for Mysql2, the shapes its adapter code produces.
#
# libpq and Mysql2 report a rejected password as the same class chain as a refused connection (PG::ConnectionBad /
# Mysql2::Error::ConnectionError), so the check withholds both. :auth_rejected carries a message that resembles the
# server's wording, to prove that the message plays no part in the classification. Every other scenario uses a
# neutral message; all of them are stand-ins, never text a server printed.
module AdapterErrorChains # rubocop:disable Metrics/ModuleLength -- a table of scenarios
  # A stand-in for the mysql2 gem (it needs the MySQL client library, which the bundle does not install). It
  # reproduces the gem's lib/mysql2/error.rb class tree and constructor, so the chains have the real shape.
  def self.mysql2
    ::Mysql2
  end

  def stub_mysql2_adapter
    return if defined?(::Mysql2::Error::ConnectionError)

    error = Class.new(StandardError) do
      attr_reader :error_number, :sql_state

      def initialize(msg, server_version = nil, error_number = nil, sql_state = nil)
        @server_version = server_version
        @error_number = error_number
        @sql_state = sql_state
        super(msg)
      end
    end
    stub_const("Mysql2", Module.new) unless defined?(::Mysql2)
    stub_const("Mysql2::Error", error)
    stub_const("Mysql2::Error::ConnectionError", Class.new(error))
    stub_const("Mysql2::Error::TimeoutError", Class.new(error))
  end

  def self.pg
    require "pg"
    ::PG
  end

  def self.sqlite3
    require "sqlite3"
    ::SQLite3
  end

  # name => { real_server:, why:, items: -> { [outermost, ..., driver error] } }
  SCENARIOS = {
    postgresql: {
      refused: { real_server: true, why: "closed local port",
                 items: -> { [::ActiveRecord::ConnectionNotEstablished, pg::ConnectionBad] } },
      unresolvable_host: { real_server: true, why: "a .invalid host name",
                           items: -> { [::ActiveRecord::ConnectionNotEstablished, pg::ConnectionBad] } },
      connect_timeout: { real_server: true, why: "a listener that accepts and never answers (connect_timeout)",
                         items: -> { [::ActiveRecord::ConnectionNotEstablished, pg::ConnectionBad] } },
      not_postgres: { real_server: true, why: "a listener that answers HTTP",
                      items: -> { [::ActiveRecord::ConnectionNotEstablished, pg::ConnectionBad] } },
      auth_rejected: { real_server: true, why: "wrong password / unknown user (same class chain as refused)",
                       message: 'FATAL:  password authentication failed for user "private"',
                       items: -> { [::ActiveRecord::ConnectionNotEstablished, pg::ConnectionBad] } },
      missing_database: { real_server: true, why: "database that does not exist",
                          items: -> { [::ActiveRecord::NoDatabaseError, pg::ConnectionBad] } },
      statement_timeout: { real_server: true, why: "statement_timeout with pg_sleep",
                           items: -> { [::ActiveRecord::QueryCanceled, pg::QueryCanceled] } },
      lock_timeout: { real_server: true, why: "lock_timeout against a table another session locked",
                      items: -> { [::ActiveRecord::LockWaitTimeout, pg::LockNotAvailable] } },
      pool_timeout: { real_server: true, why: "pool of one, checkout_timeout (no driver error, no cause)",
                      items: -> { [::ActiveRecord::ConnectionTimeoutError] } },
      adapter_not_found: { real_server: true, why: "unknown adapter name (no driver error, no cause)",
                           items: -> { [::ActiveRecord::AdapterNotFound] } },
      adapter_not_specified: { real_server: true, why: "config without adapter (no driver error, no cause)",
                               items: -> { [::ActiveRecord::AdapterNotSpecified] } },
      bad_option: { real_server: true, why: "invalid sslmode value",
                    items: -> { [::ActiveRecord::ConnectionNotEstablished, pg::ConnectionBad] } },
      connection_lost: { real_server: true, why: "pg_terminate_backend(pg_backend_pid()) on a live session",
                         items: -> { [::ActiveRecord::ConnectionFailed, pg::ConnectionBad] } }
    },
    mysql2: {
      refused: { real_server: false, why: "no MySQL server or client library in the bundle (compose has only PostgreSQL); " \
                                          "the adapter turns errno 2003 and 2005 into DatabaseConnectionError",
                 items: -> { [::ActiveRecord::DatabaseConnectionError, mysql2::Error::ConnectionError] } },
      connect_timeout: { real_server: false, why: "as :refused, for an errno the adapter does not translate",
                         items: -> { [::ActiveRecord::ConnectionNotEstablished, mysql2::Error::ConnectionError] } },
      auth_rejected: { real_server: false, why: "as :refused (errno 1045, DatabaseConnectionError.username_error)",
                       message: "Access denied for user 'private'@'localhost' (using password: YES)",
                       items: -> { [::ActiveRecord::DatabaseConnectionError, mysql2::Error::ConnectionError] } },
      missing_database: { real_server: false, why: "as :refused (errno 1049)",
                          items: -> { [::ActiveRecord::NoDatabaseError, mysql2::Error] } },
      statement_timeout: { real_server: false, why: "as :refused (errno 3024, max_execution_time)",
                           items: -> { [::ActiveRecord::StatementTimeout, mysql2::Error] } },
      lock_timeout: { real_server: false, why: "as :refused (errno 1205)",
                      items: -> { [::ActiveRecord::LockWaitTimeout, mysql2::Error::TimeoutError] } },
      server_gone: { real_server: false, why: "as :refused (errno 2006)",
                     items: -> { [::ActiveRecord::ConnectionFailed, mysql2::Error::ConnectionError] } }
    },
    sqlite3: {
      missing_directory: { real_server: true, why: "real SQLite engine, database path below a regular file",
                           items: -> { [::ActiveRecord::NoDatabaseError, Errno::EEXIST] } },
      cannot_open: { real_server: true, why: "real SQLite engine, database path that is a directory",
                     items: -> { [::ActiveRecord::StatementInvalid, sqlite3::CantOpenException] } },
      busy: { real_server: false, why: "needs a second connection holding the write lock past the busy timeout",
              items: -> { [::ActiveRecord::StatementTimeout, sqlite3::BusyException] } },
      directory_not_readable: { real_server: false,
                                why: "file permissions are environment-dependent (root ignores modes); the adapter " \
                                     "raises NoDatabaseError for any SystemCallError from mkdir_p",
                                items: -> { [::ActiveRecord::NoDatabaseError, Errno::EACCES] } },
      readonly: { real_server: false, why: "a read-only database file is environment-dependent (root ignores modes)",
                  items: -> { [::ActiveRecord::StatementInvalid, sqlite3::ReadOnlyException] } },
      permission: { real_server: false, why: "same: file permissions are environment-dependent",
                    items: -> { [::ActiveRecord::StatementInvalid, sqlite3::PermissionException] } },
      corrupt: { real_server: false, why: "a corrupt file is not part of a health check scenario worth a binary fixture",
                 items: -> { [::ActiveRecord::StatementInvalid, sqlite3::NotADatabaseException] } }
    }
  }.freeze

  def adapter_chain_names(adapter)
    SCENARIOS.fetch(adapter).keys
  end

  # Scenarios of an adapter that cannot be reproduced against a real database (the fixture-only ones).
  def adapter_fixture_only(adapter)
    SCENARIOS.fetch(adapter).reject { |_, scenario| scenario[:real_server] }.keys
  end

  # The chain for a scenario, outermost error first. A message overrides the scenario's own.
  def adapter_chain(adapter, name, message: nil)
    stub_mysql2_adapter if adapter == :mysql2
    scenario = SCENARIOS.fetch(adapter).fetch(name)
    message ||= scenario.fetch(:message, "private context")
    items = AdapterErrorChains.instance_exec(&scenario[:items]).map do |klass|
      klass.instance_method(:initialize).arity.zero? ? klass.new : klass.new(message)
    end
    chained(*items)
  end
end

RSpec.configure do |config|
  config.include AdapterErrorChains
end
