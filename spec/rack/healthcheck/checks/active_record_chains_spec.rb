# frozen_string_literal: true

require "spec_helper"
require "active_record"
require "pg"
require "sqlite3"

# The check's contract against the adapter error chains of spec/support/error_chains.rb: PostgreSQL, Mysql2 and
# SQLite3 errors wrapped as the #cause of an ActiveRecord error. The real_server scenarios are proven equal to a
# real server's chain in adapter_error_chains_spec.rb; the others (all of Mysql2, some SQLite3 and PostgreSQL ones)
# are fixtures only.
describe Rack::Healthcheck::Checks::ActiveRecord, "adapter error chains" do
  let(:check) { described_class.new("name") }

  def code_for(error) = check.send(:error_code_for, error)

  # adapter => { scenario => expected code }. Every modelled scenario must be listed (checked below).
  expected = {
    postgresql: {
      refused: nil, unresolvable_host: nil, connect_timeout: nil, not_postgres: nil, auth_rejected: nil,
      missing_database: nil, bad_option: nil, connection_lost: nil,
      statement_timeout: :timeout, lock_timeout: :timeout, pool_timeout: :timeout,
      adapter_not_found: :misconfigured, adapter_not_specified: :misconfigured
    },
    mysql2: {
      refused: nil, connect_timeout: nil, auth_rejected: nil,
      missing_database: :misconfigured, statement_timeout: :timeout, lock_timeout: :timeout,
      server_gone: :connection_error
    },
    sqlite3: {
      missing_directory: :misconfigured, cannot_open: nil, busy: :timeout,
      directory_not_readable: nil, readonly: nil, permission: nil, corrupt: nil
    }
  }.freeze

  it "has an expectation for every modelled scenario" do
    expect(expected.transform_values { |list| list.keys.sort })
      .to eq(AdapterErrorChains::SCENARIOS.transform_values { |list| list.keys.sort })
  end

  expected.each do |adapter, scenarios|
    describe adapter.to_s do
      scenarios.each do |name, code|
        it "maps #{name} to #{code.inspect}" do
          expect(code_for(adapter_chain(adapter, name))).to eq(code)
        end
      end
    end
  end

  describe "withheld failures" do
    it "publishes no code for a rejected login, whatever the adapter" do
      expect(%i[postgresql mysql2].map { |adapter| code_for(adapter_chain(adapter, :auth_rejected)) }).to eq([nil, nil])
    end

    it "publishes no code for a rejected login even if its message talks about a timeout or refusal" do
      error = adapter_chain(:postgresql, :auth_rejected, message: "connection refused: timeout expired, password failed")

      expect(code_for(error)).to be_nil
    end

    it "classifies by class, never by message" do
      error = adapter_chain(:postgresql, :statement_timeout, message: "no such table")

      expect(code_for(error)).to eq(:timeout)
    end

    it "withholds the permission and authorization failures of every driver, however deeply they are wrapped" do
      withheld = [PG::InsufficientPrivilege, PG::InvalidPassword, PG::InvalidAuthorizationSpecification,
                  SQLite3::PermissionException, SQLite3::AuthorizationException, SQLite3::CantOpenException,
                  Errno::EACCES, Errno::EPERM]
      codes = withheld.flat_map do |driver_error|
        [chained(ActiveRecord::StatementInvalid, driver_error),
         chained(ActiveRecord::ConnectionFailed, driver_error),
         chained(ActiveRecord::StatementTimeout, ActiveRecord::ConnectionTimeoutError, driver_error),
         chained(ActiveRecord::NoDatabaseError, Errno::ECONNREFUSED, driver_error)].map { |error| code_for(error) }
      end

      expect(codes.uniq).to eq([nil])
    end
  end

  describe "withheld outer errors" do
    it "publishes no code when a withheld error wraps a cause that would map to a code" do
      codes = [chained(ActiveRecord::DatabaseConnectionError, Errno::ECONNREFUSED),
               chained(PG::InsufficientPrivilege, Timeout::Error),
               chained(SQLite3::CantOpenException, Errno::ETIMEDOUT)].map { |error| code_for(error) }

      expect(codes).to eq([nil, nil, nil])
    end
  end

  describe "deep cause chains" do
    it "finds a timeout at the root of a long chain" do
      error = chained(ActiveRecord::StatementInvalid, RuntimeError, ArgumentError, ActiveRecord::ConnectionFailed, Timeout::Error)

      expect(code_for(error)).to eq(:timeout)
    end

    it "classifies an adapter error wrapped by application errors" do
      error = chained(RuntimeError, ActiveRecord::ConnectionTimeoutError)

      expect(code_for(error)).to eq(:timeout)
    end

    it "classifies a driver error under several wrappers" do
      error = chained(StandardError, ActiveRecord::StatementInvalid, ActiveRecord::ConnectionFailed, Errno::ECONNRESET)

      expect(code_for(error)).to eq(:connection_error)
    end

    it "gives no code when nothing in the chain is known" do
      expect(code_for(chained(RuntimeError, ArgumentError, ActiveRecord::StatementInvalid, KeyError))).to be_nil
    end

    it "gives the root cause priority over the wrapper (a timeout inside a connection failure)" do
      expect(code_for(chained(ActiveRecord::ConnectionFailed, Errno::ETIMEDOUT))).to eq(:timeout)
    end

    it "stays bounded and safe on a self-referencing cause chain" do
      error = RuntimeError.new("loop")
      allow(error).to receive(:cause).and_return(error)

      expect(code_for(error)).to be_nil
    end

    it "still finds a withheld failure within the chain limit of a very deep chain" do
      classes = [ActiveRecord::ConnectionFailed, *Array.new(5, RuntimeError), PG::InvalidPassword]

      expect(code_for(chained(*classes))).to be_nil
    end
  end

  describe "unknown errors" do
    it "never emits a code outside the vocabulary for any scenario or probe error" do
      scenarios = AdapterErrorChains::SCENARIOS.flat_map { |adapter, list| list.keys.map { |name| adapter_chain(adapter, name) } }
      probes = [ActiveRecord::StatementInvalid.new, ActiveRecord::Deadlocked.new, ActiveRecord::RecordNotFound.new,
                ActiveRecord::NoDatabaseError.new, RuntimeError.new, Exception.new, NoMethodError.new, nil, "text"]
      codes = (scenarios + probes).map { |error| code_for(error) }

      expect(codes - [nil] - Rack::Healthcheck::Checks::ErrorCode::CODES).to be_empty
    end

    it "publishes nothing for an unknown failure of a real run" do
      allow(ActiveRecord::Base).to receive(:with_connection).and_raise(adapter_chain(:sqlite3, :corrupt))
      check.run

      expect([check.status, check.public_diagnostics]).to eq([false, {}])
    end
  end
end
