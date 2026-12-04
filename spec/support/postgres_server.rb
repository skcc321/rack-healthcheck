# frozen_string_literal: true

require "securerandom"
require "socket"

# Connection settings and failure makers for the specs that run a check against a real PostgreSQL (the ActiveRecord
# check today). CI starts the server from spec/compose.yaml; locally
#   docker compose -f spec/compose.yaml up --detach --wait postgres
#   POSTGRES_TEST_USER=healthcheck POSTGRES_TEST_PASSWORD=healthcheck-dev bundle exec rspec
# (set POSTGRES_TEST_PORT if 5432 is taken; POSTGRES_TEST_HOST is optional). Without a server, any container
# runtime or a PostgreSQL binary started by hand on that port works the same way.
#
#   describe Checks::ActiveRecord, "against a real server" do
#     include PostgresServer
#     next unless postgres_server_configured?   # skips (raises in CI) when the variables are missing
#
#     it "..." do
#       error = failure_from(postgres_config(host: "nonexistent.invalid"))
#       ...
#
# Every helper builds a config for ActiveRecord's establish_connection on a throwaway abstract class, so nothing
# touches ActiveRecord::Base and a failing connection cannot leak into other examples.
module PostgresServer
  CONNECT_TIMEOUT = 2

  def self.configured?
    !ENV["POSTGRES_TEST_USER"].to_s.empty? && !ENV["POSTGRES_TEST_PASSWORD"].to_s.empty?
  end

  # In a describe block: defines a single skipped example (a failing one in CI, where a missing server must never
  # pass silently) and returns false, so the caller can stop defining the real-server examples.
  def postgres_server_configured?
    return true if PostgresServer.configured?

    it "needs POSTGRES_TEST_USER and POSTGRES_TEST_PASSWORD" do
      raise "POSTGRES_TEST_USER and POSTGRES_TEST_PASSWORD must be set in CI" if ENV["CI"]

      skip "set POSTGRES_TEST_USER and POSTGRES_TEST_PASSWORD to run the real-server examples"
    end
    false
  end

  def postgres_port
    Integer(ENV["POSTGRES_TEST_PORT"].to_s.empty? ? "5432" : ENV.fetch("POSTGRES_TEST_PORT", nil))
  end

  # The settings of a working login with short timeouts; overrides replace or (with nil) remove a key.
  def postgres_config(**overrides)
    { adapter: "postgresql", host: ENV["POSTGRES_TEST_HOST"].to_s.empty? ? "127.0.0.1" : ENV.fetch("POSTGRES_TEST_HOST", nil),
      port: postgres_port, username: ENV.fetch("POSTGRES_TEST_USER"), password: ENV.fetch("POSTGRES_TEST_PASSWORD"),
      database: "postgres",
      connect_timeout: CONNECT_TIMEOUT, checkout_timeout: CONNECT_TIMEOUT }.merge(overrides).compact
  end

  # A port nothing listens on (bound and released, so connecting is refused).
  def closed_port
    TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
  end

  # A listener that accepts connections and never answers, like a firewalled or hung server. Returns [port, stop].
  def silent_listener
    server = TCPServer.new("127.0.0.1", 0)
    clients = []
    thread = Thread.new { loop { clients << server.accept } }
    [server.addr[1], lambda {
      thread.kill
      thread.join
      clients.each(&:close)
      server.close
    }]
  end

  # A listener that answers any connection with an HTTP response, like a web server on the database port.
  def http_listener
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      loop do
        client = server.accept
        begin
          client.write("HTTP/1.1 400 Bad Request\r\n\r\n")
        rescue SystemCallError, IOError
          nil # the client may hang up before the answer is written
        ensure
          client.close
        end
      end
    end
    [server.addr[1], lambda {
      thread.kill
      thread.join
      server.close
    }]
  end

  # Holds a connection of a pool checked out while the block runs, then releases it; returns the block's value.
  # The holder reports in over a queue, so the block starts only once the pool is really exhausted (no sleeps).
  # `around` runs a block with the pool whose connection is held (default: ActiveRecord::Base).
  def hold_connection(around = ->(&probe) { ActiveRecord::Base.with_connection(&probe) })
    held = Queue.new
    release = Queue.new
    holder = Thread.new { around.call { (held << true) && release.pop } }
    raise "the holder did not check out a connection" unless held.pop(timeout: 10)

    yield
  ensure
    release << true
    holder&.join
  end

  # Runs sql through a fresh pool for the config, as the check does, and returns the error ActiveRecord raised
  # (with its #cause chain), or fails if the database did not fail. The pool is removed again.
  def failure_from(config, sql = "SELECT 1 + 1")
    pool_class = Class.new(ActiveRecord::Base) { def self.name = "PostgresServerSpec#{object_id}" }
    pool_class.establish_connection(config)
    pool_class.with_connection { |connection| connection.select_value(sql) }
    raise "the database did not fail"
  rescue ActiveRecord::ActiveRecordError => e
    e
  ensure
    pool_class&.remove_connection
  end

  # Creates a table, locks it from a second connection and yields a config whose statements wait for the lock and
  # give up after lock_timeout; used to get ActiveRecord::LockWaitTimeout from the real server.
  def with_locked_table(lock_timeout_ms: 200)
    table = "healthcheck_lock_#{SecureRandom.hex(4)}"
    locker = Class.new(ActiveRecord::Base) { def self.name = "PostgresServerLock#{object_id}" }
    locker.establish_connection(postgres_config)
    locker.with_connection do |connection|
      connection.execute("CREATE TABLE #{table} (id integer)")
      begin
        connection.transaction do
          connection.execute("LOCK TABLE #{table} IN ACCESS EXCLUSIVE MODE")
          yield postgres_config(variables: { lock_timeout: lock_timeout_ms }), "SELECT count(*) FROM #{table}"
        end
      ensure
        connection.execute("DROP TABLE IF EXISTS #{table}")
      end
    end
  ensure
    locker&.remove_connection
  end
end

RSpec.configure do |config|
  config.extend PostgresServer
  config.include PostgresServer
end
