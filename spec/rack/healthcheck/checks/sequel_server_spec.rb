# frozen_string_literal: true

require "spec_helper"
require "logger"
require "pg"
require "securerandom"
require "sequel"
require "socket"
require "stringio"

# Runs the Sequel check against a real PostgreSQL. CI starts one from spec/compose.yaml; locally
#   docker compose -f spec/compose.yaml up --detach --wait postgres
#   POSTGRES_TEST_USER=healthcheck POSTGRES_TEST_PASSWORD=healthcheck-dev bundle exec rspec
# (set POSTGRES_TEST_PORT if 5432 is taken). In CI they never skip silently.
describe Rack::Healthcheck::Checks::Sequel, "against a real server" do
  if ENV["POSTGRES_TEST_USER"].to_s.empty? || ENV["POSTGRES_TEST_PASSWORD"].to_s.empty?
    it "needs POSTGRES_TEST_USER and POSTGRES_TEST_PASSWORD" do
      raise "POSTGRES_TEST_USER and POSTGRES_TEST_PASSWORD must be set in CI" if ENV["CI"]

      skip "set POSTGRES_TEST_USER and POSTGRES_TEST_PASSWORD to run the real-server examples"
    end
  else
    let(:user) { ENV.fetch("POSTGRES_TEST_USER") }
    let(:password) { ENV.fetch("POSTGRES_TEST_PASSWORD") }
    let(:port) { Integer(ENV["POSTGRES_TEST_PORT"].to_s.empty? ? "5432" : ENV.fetch("POSTGRES_TEST_PORT", nil)) }
    let(:database) { "healthcheck_test" }
    let(:check) { described_class.new("name", { url: url_for }) }

    def url_for(user: self.user, password: self.password, port: self.port, database: self.database, host: "127.0.0.1")
      "postgres://#{user}:#{password}@#{host}:#{port}/#{database}"
    end

    def closed_port
      TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    end

    def result_for(**url_parts)
      probe = described_class.new("name", { url: url_for(**url_parts) })
      probe.run
      [probe.status, probe.public_diagnostics]
    end

    # What the real server makes Sequel and the driver raise, so the mapping is tested against real exceptions.
    def failure(connect_options: {}, **url_parts, &statement)
      statement ||= ->(db) { db.get("1 + 1") }
      Sequel.connect(url_for(**url_parts), connect_options) { |db| statement.call(db) }
    rescue StandardError => e
      e
    else
      raise "the server did not fail"
    end

    def as_admin(&)
      Sequel.connect(url_for(database: "postgres"), &)
    end

    # The server's own words, from the innermost error: proves a failure is the one the example is named after,
    # not just another PG::ConnectionBad (the driver raises that for all of them).
    def server_message(error)
      error = error.cause while error.cause
      error.message
    end

    it "is healthy with the right login and publishes no code" do
      expect(result_for).to eq([true, {}])
    end

    it "runs the existing query on an application-owned database" do
      sql = StringIO.new
      Sequel.connect(url_for, pool_class: :timed_queue, max_connections: 1, pool_timeout: 0.1, loggers: [Logger.new(sql)]) do |db|
        pid = db.get(Sequel.function(:pg_backend_pid))
        sql.truncate(0)
        sql.rewind
        probe = described_class.new("name", { client: db })
        probe.run

        expect([probe.status, probe.public_diagnostics]).to eq([true, {}])
        expect(sql.string).to include(%q(SELECT '1 + 1' AS "v" LIMIT 1))
        # A different thread cannot take a reentrant lease; the same PID proves the session was not replaced.
        expect(Thread.new { db.get(Sequel.function(:pg_backend_pid)) }.value).to eq(pid)
      end
    end

    it "reports a checkout timeout when the application holds the only pool connection" do
      Sequel.connect(url_for, pool_class: :timed_queue, max_connections: 1, pool_timeout: 0.1) do |db|
        probe = described_class.new("name", { client: db })
        allow(Rack::Healthcheck.configuration).to receive(:checks).and_return([probe])
        report = Rack::Healthcheck::Actions::Complete.new("/healthcheck/complete", "GET")

        db.synchronize do
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          status, _, body = report.get # The endpoint runs the probe on a different thread.
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
          entry = JSON.parse(body.join).fetch("checks").first

          expect(status).to eq(503)
          expect(entry.except("time")).to eq(
            "name" => "name", "type" => "DATABASE", "status" => false, "optional" => false, "error_code" => "timeout"
          )
          expect(elapsed).to be_between(0.1, 3)
        end

        expect(report.get.first).to eq(200)
        expect(probe.public_diagnostics).to eq({})
      end
    end

    it "reports a rejected password with no code" do
      wrong = "wrong-#{SecureRandom.hex(4)}"
      error = failure(password: wrong)

      expect(chain_of(error)).to eq([Sequel::DatabaseConnectionError, PG::ConnectionBad])
      expect(server_message(error)).to match(/password authentication failed/)
      expect(check.send(:error_code_for, error)).to be_nil
      expect(result_for(password: wrong)).to eq([false, {}])
    end

    it "reports an unknown role with no code" do
      role = "nobody_#{SecureRandom.hex(4)}"
      error = failure(user: role)

      # scram-sha-256 answers an unknown role like a wrong password, so the server does not reveal which it was.
      expect(server_message(error)).to match(/password authentication failed/)
      expect(result_for(user: role)).to eq([false, {}])
    end

    it "reports a database that does not exist with no code" do
      missing = "missing_#{SecureRandom.hex(4)}"

      expect(server_message(failure(database: missing))).to match(/does not exist/)
      expect(result_for(database: missing)).to eq([false, {}])
    end

    it "reports a role that may not connect to the database with no code" do
      role = "nopriv_#{SecureRandom.hex(4)}"
      db_name = "nopriv_db_#{SecureRandom.hex(4)}"
      role_password = SecureRandom.hex(8)
      as_admin do |db|
        db.run(%(CREATE ROLE "#{role}" LOGIN PASSWORD '#{role_password}'))
        db.run(%(CREATE DATABASE "#{db_name}"))
        db.run(%(REVOKE CONNECT ON DATABASE "#{db_name}" FROM PUBLIC))
      end

      error = failure(user: role, password: role_password, database: db_name)

      expect(chain_of(error)).to eq([Sequel::DatabaseConnectionError, PG::ConnectionBad])
      expect(server_message(error)).to match(/permission denied/)
      expect(check.send(:error_code_for, error)).to be_nil
      expect(result_for(user: role, password: role_password, database: db_name)).to eq([false, {}])
    ensure
      as_admin do |db|
        db.run(%(DROP DATABASE IF EXISTS "#{db_name}"))
        db.run(%(DROP ROLE IF EXISTS "#{role}"))
      end
    end

    it "reports a statement refused for lack of privilege with no code" do
      role = "reader_#{SecureRandom.hex(4)}"
      role_password = SecureRandom.hex(8)
      as_admin { |db| db.run(%(CREATE ROLE "#{role}" LOGIN PASSWORD '#{role_password}')) }

      error = failure(user: role, password: role_password) { |db| db.run("CREATE ROLE other_#{role}") }

      expect(chain_of(error)).to eq([Sequel::DatabaseError, PG::InsufficientPrivilege])
      expect(check.send(:error_code_for, error)).to be_nil
    ensure
      as_admin { |db| db.run(%(DROP ROLE IF EXISTS "#{role}")) }
    end

    # The pg driver raises the same PG::ConnectionBad, with no cause, for a refused connection, an unresolvable host
    # and a rejected login, and the check withholds that class so that a rejected login publishes no code. So a
    # stopped server publishes none either; these examples pin that, and are the ones to change if the check ever
    # learns to tell them apart. connection_error is covered with error chains in sequel_spec.rb.
    it "publishes no code for a server that is not running (a closed port)" do
      port = closed_port
      error = failure(port: port)

      expect(chain_of(error)).to eq([Sequel::DatabaseConnectionError, PG::ConnectionBad])
      expect(server_message(error)).to match(/refused|could not connect/i)
      expect(check.send(:error_code_for, error)).to be_nil
      expect(result_for(port: port)).to eq([false, {}])
    end

    it "publishes no code for an unresolvable host" do
      expect(server_message(failure(host: "no-such-host.invalid"))).to match(/translate host name|not known|resolution/i)
      expect(result_for(host: "no-such-host.invalid")).to eq([false, {}])
    end

    it "publishes no code for a connection the server closed under a running check" do
      error = failure do |db|
        pid = db.get(Sequel.function(:pg_backend_pid))
        # With a timeout (ms) the function returns once the backend has exited, which removes most of the race; the
        # expectations below accept either way the driver can report the dead socket.
        as_admin { |admin| admin.get(Sequel.function(:pg_terminate_backend, pid, 5000)) }
        db.get(1)
      end

      # Which driver call notices the dead socket decides the class under the disconnect error: ConnectionBad is
      # withheld (it is also what a rejected login raises), UnableToSend is a plain connection failure.
      expect(chain_of(error).first).to eq(Sequel::DatabaseDisconnectError)
      expect(chain_of(error).last).to eq(PG::ConnectionBad).or eq(PG::UnableToSend)
      expect(check.send(:error_code_for, error)).to eq(chain_of(error).include?(PG::ConnectionBad) ? nil : :connection_error)
    end

    it "reports a statement the server cancels for running too long as timeout" do
      error = failure(connect_options: { driver_options: { options: "-c statement_timeout=200" } }) { |db| db.run("SELECT pg_sleep(5)") }

      expect(chain_of(error)).to eq([Sequel::DatabaseError, PG::QueryCanceled])
      expect(check.send(:error_code_for, error)).to eq(:timeout)
    end

    it "reports an error of the statement itself with no code" do
      error = failure { |db| db.get(Sequel.lit("no_such_column")) }

      expect(chain_of(error)).to eq([Sequel::DatabaseError, PG::UndefinedColumn])
      expect(check.send(:error_code_for, error)).to be_nil
    end

    it "does not publish the host, user, password or database of a failed check" do
      wrong = "wrong-#{SecureRandom.hex(4)}"
      refused_port = closed_port
      misconfigured = described_class.new("name", { url: url_for.sub("postgres", "nosuchadapter") })
      misconfigured.run
      published = [result_for(password: wrong).last, result_for(port: refused_port).last, misconfigured.public_diagnostics].join
      # The whole response a failing check produces, not only its diagnostics.
      allow(Rack::Healthcheck.configuration).to receive(:checks)
        .and_return([described_class.new("name", { url: url_for(password: wrong) })])
      response_body = Rack::Healthcheck::Actions::Complete.new("/healthcheck/complete", "GET").get.last.join
      published += response_body.gsub(/"time":[^,}]*/, "")

      expect(JSON.parse(response_body).fetch("checks").first).not_to have_key("error_code")

      expect(misconfigured.public_diagnostics).to eq({ error_code: :misconfigured })

      [wrong, password, user, database, "127.0.0.1", port.to_s, refused_port.to_s].each do |secret|
        expect(published).not_to include(secret)
      end
    end
  end
end
