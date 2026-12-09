# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "active_record"

describe Rack::Healthcheck::Checks::ActiveRecord do
  let(:active_record_check) { described_class.new("name") }
  let(:connection_pool) { double("ARconnectionPool", select_value: "2") }

  describe ".new" do
    it "sets type as DATABASE" do
      expect(active_record_check.type).to eq(Rack::Healthcheck::Type::DATABASE)
    end
  end

  describe "#run" do
    subject(:run_it) { active_record_check.run }

    context "when database is up" do
      before do
        allow(ActiveRecord::Base).to receive(:with_connection).and_yield(connection_pool)
      end

      it "sets status to true" do
        run_it

        expect(active_record_check.status).to be_truthy
      end
    end

    context "when database is down" do
      before do
        allow(ActiveRecord::Base).to receive(:with_connection)
          .and_raise(ActiveRecord::ConnectionNotEstablished)
      end

      it "sets status to false" do
        run_it

        expect(active_record_check.status).to be_falsy
      end
    end

    context "with a configured role and shard" do
      let(:active_record_check) do
        described_class.new("name", connected_to: { role: :reading, shard: :replica })
      end

      it "runs the probe inside the configured connection context" do
        inside_context = false
        allow(ActiveRecord::Base).to receive(:connected_to).with(role: :reading, shard: :replica) do |&query|
          inside_context = true
          query.call
        ensure
          inside_context = false
        end
        expect(ActiveRecord::Base).to receive(:with_connection) do |&probe|
          expect(inside_context).to be(true)
          probe.call(connection_pool)
        end
        expect(connection_pool).to receive(:select_value).with("SELECT 1 + 1").and_return("2")

        run_it

        expect(active_record_check.status).to be(true)
      end
    end

    it "sets elapsed_time" do
      run_it

      expect(active_record_check.elapsed_time).to_not be_nil
    end
  end

  describe "failure codes" do
    # The driver gems are optional, so their errors are stand-ins shaped like the real ones (pg 1.7, mysql2 0.5,
    # sqlite3 2.10): a PG::ConnectionBad for every connect failure, Mysql2 errors by error number.
    before do
      stub_const("PG::Error", Class.new(StandardError))
      stub_const("PG::ConnectionBad", Class.new(PG::Error))
      stub_const("PG::InvalidPassword", Class.new(PG::Error))
      stub_const("PG::InsufficientPrivilege", Class.new(PG::Error))
      stub_const("PG::InvalidAuthorizationSpecification", Class.new(PG::Error))
      stub_const("Mysql2::Error", Class.new(StandardError))
      stub_const("Mysql2::Error::ConnectionError", Class.new(Mysql2::Error))
      stub_const("Mysql2::Error::TimeoutError", Class.new(Mysql2::Error))
      stub_const("SQLite3::Exception", Class.new(StandardError))
      %w[BusyException CantOpenException PermissionException AuthorizationException
         NotADatabaseException].each do |name|
        stub_const("SQLite3::#{name}", Class.new(SQLite3::Exception))
      end
    end

    let(:check) { described_class.new("name") }

    it_behaves_like "an error code hook",
                    -> { described_class.new("name") },
                    { ActiveRecord::ConnectionTimeoutError.new => :timeout,
                      ActiveRecord::ExclusiveConnectionTimeoutError.new => :timeout,
                      ActiveRecord::StatementTimeout.new => :timeout,
                      ActiveRecord::QueryCanceled.new => :timeout,
                      ActiveRecord::AdapterTimeout.new => :timeout,
                      ActiveRecord::LockWaitTimeout.new => :timeout,
                      Errno::ETIMEDOUT.new => :timeout,
                      ActiveRecord::ConnectionFailed.new => :connection_error,
                      Errno::ECONNREFUSED.new => :connection_error,
                      ActiveRecord::AdapterNotSpecified.new => :misconfigured,
                      ActiveRecord::AdapterNotFound.new => :misconfigured,
                      ActiveRecord::ConnectionNotDefined.new => :misconfigured,
                      ActiveRecord::NoDatabaseError.new => :misconfigured,
                      LoadError.new => :misconfigured,
                      ActiveRecord::ConfigurationError.new => nil,
                      Errno::EACCES.new => nil,
                      Errno::EPERM.new => nil,
                      ActiveRecord::DatabaseConnectionError.new => nil,
                      ActiveRecord::ConnectionNotEstablished.new => nil,
                      ActiveRecord::StatementInvalid.new => nil,
                      ActiveRecord::Deadlocked.new => nil,
                      ArgumentError.new => nil, RuntimeError.new => nil }

    {
      # Pool and configuration failures that ActiveRecord raises without a driver.
      "a pool check-out timeout" => [["ActiveRecord::ConnectionTimeoutError"], :timeout],
      "a role or shard without a connection pool" => [["ActiveRecord::ConnectionNotDefined"], :misconfigured],
      # PostgreSQL: one driver class covers a refused connection, a rejected password and an unknown database.
      "a refused PostgreSQL connection" =>
        [["ActiveRecord::DatabaseConnectionError", "PG::ConnectionBad"], nil],
      "a rejected PostgreSQL password" =>
        [["ActiveRecord::DatabaseConnectionError", "PG::ConnectionBad"], nil],
      "a PostgreSQL user named like the database" =>
        [["ActiveRecord::NoDatabaseError", "PG::ConnectionBad"], nil],
      "a PostgreSQL connect failure to the postgres database" =>
        [["ActiveRecord::ConnectionNotEstablished", "PG::ConnectionBad"], nil],
      "a PostgreSQL connection lost during a query" =>
        [["ActiveRecord::ConnectionFailed", "PG::ConnectionBad"], nil],
      "a PostgreSQL password failure under a refused connection" =>
        [["ActiveRecord::ConnectionFailed", "PG::ConnectionBad", "PG::InvalidPassword"], nil],
      "a PostgreSQL permission failure" =>
        [["ActiveRecord::StatementInvalid", "PG::InsufficientPrivilege"], nil],
      "a PostgreSQL password failure under a mapped adapter error" =>
        [["ActiveRecord::ConnectionFailed", "PG::InvalidPassword"], nil],
      "a PostgreSQL permission failure under a mapped adapter error" =>
        [["ActiveRecord::ConnectionFailed", "PG::InsufficientPrivilege"], nil],
      "a PostgreSQL authorization failure under a mapped adapter error" =>
        [["ActiveRecord::ConnectionFailed", "PG::InvalidAuthorizationSpecification"], nil],
      "a SQLite permission failure under a mapped adapter error" =>
        [["ActiveRecord::ConnectionFailed", "SQLite3::PermissionException"], nil],
      "a SQLite authorization failure under a mapped adapter error" =>
        [["ActiveRecord::ConnectionFailed", "SQLite3::AuthorizationException"], nil],
      "a MySQL connection error under a statement error" =>
        [["ActiveRecord::StatementInvalid", "Mysql2::Error::ConnectionError"], nil],
      "a PostgreSQL authorization failure" =>
        [["ActiveRecord::StatementInvalid", "PG::InvalidAuthorizationSpecification"], nil],
      "a PostgreSQL statement timeout" => [["ActiveRecord::QueryCanceled", "PG::Error"], :timeout],
      # MySQL: the adapter turns access denied and unreachable host into the same DatabaseConnectionError.
      "a MySQL login rejected or host unreachable" =>
        [["ActiveRecord::DatabaseConnectionError", "Mysql2::Error::ConnectionError"], nil],
      "a MySQL login rejected under a lost connection" =>
        [["ActiveRecord::ConnectionFailed", "ActiveRecord::DatabaseConnectionError", "Mysql2::Error::ConnectionError"], nil],
      "a MySQL server lost during a query" =>
        [["ActiveRecord::ConnectionFailed", "Mysql2::Error::ConnectionError"], :connection_error],
      "a MySQL statement timeout" => [["ActiveRecord::StatementTimeout", "Mysql2::Error"], :timeout],
      "a MySQL lock wait timeout" => [["ActiveRecord::StatementInvalid", "Mysql2::Error::TimeoutError"], :timeout],
      "an unknown MySQL database" => [["ActiveRecord::NoDatabaseError", "Mysql2::Error"], :misconfigured],
      "a MySQL host that may not connect" => [["ActiveRecord::ConnectionNotEstablished", "Mysql2::Error"], nil],
      "a MySQL connect failure (the class also covers access denied)" =>
        [["ActiveRecord::ConnectionNotEstablished", "Mysql2::Error::ConnectionError"], nil],
      # SQLite3: file based, no network.
      # EACCES and EPERM reach the check as a NoDatabaseError, like a missing directory; they are permission failures.
      "a SQLite database in a directory that cannot be read" =>
        [["ActiveRecord::NoDatabaseError", "Errno::EACCES"], nil],
      "a SQLite database in a directory that may not be created" =>
        [["ActiveRecord::NoDatabaseError", "Errno::EPERM"], nil],
      "a SQLite database below a path that is not a directory" =>
        [["ActiveRecord::NoDatabaseError", "Errno::EEXIST"], :misconfigured],
      "a SQLite database file that cannot be opened" =>
        [["ActiveRecord::StatementInvalid", "SQLite3::CantOpenException"], nil],
      "a locked SQLite database" => [["ActiveRecord::StatementInvalid", "SQLite3::BusyException"], :timeout],
      "a SQLite permission failure" => [["ActiveRecord::StatementInvalid", "SQLite3::PermissionException"], nil],
      "a SQLite authorization failure" => [["ActiveRecord::StatementInvalid", "SQLite3::AuthorizationException"], nil],
      "a SQLite file that is not a database" =>
        [["ActiveRecord::StatementInvalid", "SQLite3::NotADatabaseException"], nil],
      # Plain network failures under an adapter error.
      "a refused connection under a statement error" =>
        [["ActiveRecord::StatementInvalid", "Errno::ECONNREFUSED"], :connection_error]
    }.each do |label, (classes, code)|
      it "maps #{label} to #{code.inspect}" do
        expect(check.send(:error_code_for, chained(*classes.map { |name| Object.const_get(name) })))
          .to eq(code)
      end
    end

    it "uses the driver classes that are loaded only" do
      hide_const("PG")
      hide_const("Mysql2")
      hide_const("SQLite3")

      expect(check.send(:error_code_for, chained(ActiveRecord::ConnectionFailed, Errno::ECONNRESET)))
        .to eq(:connection_error)
      expect(check.send(:error_code_for, chained(ActiveRecord::DatabaseConnectionError, StandardError))).to be_nil
    end

    def code_for(config = {})
      probe = described_class.new("name", config)
      probe.run
      [probe.status, probe.public_diagnostics]
    end

    it "reports a missing active_record gem as misconfigured" do
      probe = described_class.new("name")
      allow(probe).to receive(:require).with("active_record").and_raise(LoadError, "cannot load such file")
      probe.run

      expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
    end

    it "reports a role or shard without a pool as misconfigured" do
      allow(ActiveRecord::Base).to receive(:connected_to).and_raise(ActiveRecord::ConnectionNotDefined)

      expect(code_for(connected_to: { role: :reading, shard: :nope })).to eq([false, { error_code: :misconfigured }])
    end

    [nil, "ActiveRecord::Base", Class.new { def self.with_connection = nil }].each do |invalid|
      it "reports an invalid connection_class (#{invalid.class}) as misconfigured" do
        expect(code_for(connection_class: invalid)).to eq([false, { error_code: :misconfigured }])
      end
    end

    it "does not classify NotImplementedError from a scoped adapter as misconfigured" do
      records = Class.new(ActiveRecord::Base) { self.abstract_class = true }
      allow(records).to receive(:connected_to).with(role: :reading).and_yield
      allow(records).to receive(:with_connection).and_raise(NotImplementedError, "unimplemented adapter method")

      expect { code_for(connection_class: records, connected_to: { role: :reading }) }
        .to raise_error(NotImplementedError, "unimplemented adapter method")
    end

    it "keeps required/optional decisions: a failed optional check still reports its code" do
      allow(ActiveRecord::Base).to receive(:with_connection).and_raise(ActiveRecord::ConnectionTimeoutError)
      probe = described_class.new("name", { optional: true })
      probe.run

      expect([probe.status, probe.keep_in_pool?, probe.public_diagnostics])
        .to eq([false, true, { error_code: :timeout }])
    end

    it "publishes nothing for a rejected login" do
      allow(ActiveRecord::Base).to receive(:with_connection)
        .and_raise(chained(ActiveRecord::DatabaseConnectionError, PG::ConnectionBad))

      expect(code_for).to eq([false, {}])
    end

    it "publishes nothing but the code" do
      allow(ActiveRecord::Base).to receive(:with_connection)
        .and_raise(ActiveRecord::ConnectionFailed, "connection to db.internal.example:5432 failed")

      expect(code_for).to eq([false, { error_code: :connection_error }])
    end
  end
end
