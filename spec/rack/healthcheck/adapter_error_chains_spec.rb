# frozen_string_literal: true

require "spec_helper"
require "active_record"
require "tempfile"
require "tmpdir"

# Keeps the adapter chain fixtures (spec/support/error_chains.rb) honest: every scenario builds with the cause
# chain it declares, and the scenarios marked real_server produce that same class chain on a real PostgreSQL or
# SQLite3. The check specs can then rely on a fixture being what the adapter raises.
describe AdapterErrorChains do
  AdapterErrorChains::SCENARIOS.each do |adapter, scenarios|
    describe adapter.to_s do
      scenarios.each do |name, scenario|
        it "builds #{name} with the driver error as the cause" do
          error = adapter_chain(adapter, name)
          declared = described_class.instance_exec(&scenario[:items])

          expect(chain_of(error)).to eq(declared)
          expect(scenario[:why]).not_to be_empty
        end
      end
    end
  end

  it "uses a neutral message unless the scenario carries its own" do
    expect(adapter_chain(:postgresql, :refused).message).to eq("private context")
    expect(adapter_chain(:postgresql, :auth_rejected).message).to include("password authentication failed")
  end

  it "lists the scenarios that cannot run against a real database" do
    expect(adapter_fixture_only(:mysql2)).to eq(adapter_chain_names(:mysql2))
    expect(adapter_fixture_only(:postgresql)).to be_empty
  end

  describe "against a real PostgreSQL" do
    next unless postgres_server_configured?

    def chain_names_of(error) = chain_of(error).map(&:name)

    def expect_real(name, config, sql = "SELECT 1 + 1")
      expect(chain_names_of(failure_from(config, sql))).to eq(chain_names_of(adapter_chain(:postgresql, name)))
    end

    it("matches :refused") { expect_real(:refused, postgres_config(port: closed_port)) }
    it("matches :unresolvable_host") { expect_real(:unresolvable_host, postgres_config(host: "nonexistent.invalid")) }
    it("matches :auth_rejected") { expect_real(:auth_rejected, postgres_config(password: "wrong-#{SecureRandom.hex(4)}")) }
    it("matches :missing_database") { expect_real(:missing_database, postgres_config(database: "missing_#{SecureRandom.hex(4)}")) }
    it("matches :bad_option") { expect_real(:bad_option, postgres_config(sslmode: "bogus")) }
    it("matches :adapter_not_found") { expect_real(:adapter_not_found, postgres_config(adapter: "nope")) }
    it("matches :adapter_not_specified") { expect_real(:adapter_not_specified, postgres_config(adapter: nil)) }

    it "matches :connection_lost (the adapter wraps the dropped session's libpq error as ConnectionFailed)" do
      pool_class = Class.new(ActiveRecord::Base) { def self.name = "ConnectionLostSpec" }
      pool_class.establish_connection(postgres_config)
      error = begin
        pool_class.with_connection { |connection| connection.select_value("SELECT pg_terminate_backend(pg_backend_pid())") }
        raise "the session was not terminated"
      rescue ActiveRecord::ActiveRecordError => e
        e
      end

      expect(chain_names_of(error)).to eq(chain_names_of(adapter_chain(:postgresql, :connection_lost)))
    ensure
      pool_class&.remove_connection
    end

    it "matches :not_postgres" do
      port, stop = http_listener
      expect_real(:not_postgres, postgres_config(port: port))
    ensure
      stop&.call
    end

    it "matches :connect_timeout" do
      port, stop = silent_listener
      expect_real(:connect_timeout, postgres_config(port: port, connect_timeout: 1))
    ensure
      stop&.call
    end

    it "matches :statement_timeout" do
      expect_real(:statement_timeout, postgres_config(variables: { statement_timeout: 200 }), "SELECT pg_sleep(2)")
    end

    it "matches :lock_timeout" do
      with_locked_table { |config, sql| expect_real(:lock_timeout, config, sql) }
    end

    it "matches :pool_timeout" do
      pool_class = Class.new(ActiveRecord::Base) { def self.name = "PoolTimeoutSpec" }
      pool_class.establish_connection(postgres_config(pool: 1, checkout_timeout: 0.3))
      error = hold_connection(->(&probe) { pool_class.with_connection(&probe) }) do
        pool_class.with_connection { |connection| connection.select_value("SELECT 1") }
      rescue ActiveRecord::ActiveRecordError => e
        e
      end

      expect(chain_names_of(error)).to eq(chain_names_of(adapter_chain(:postgresql, :pool_timeout)))
    ensure
      pool_class&.remove_connection
    end
  end

  describe "against a real SQLite3" do
    def failure(path)
      pool_class = Class.new(ActiveRecord::Base) { def self.name = "SqliteSpec#{object_id}" }
      pool_class.establish_connection(adapter: "sqlite3", database: path)
      pool_class.with_connection { |connection| connection.select_value("SELECT 1") }
      raise "the database did not fail"
    rescue ActiveRecord::ActiveRecordError => e
      e
    ensure
      pool_class&.remove_connection
    end

    it "matches :cannot_open" do
      Dir.mktmpdir do |dir|
        expect(chain_of(failure(dir))).to eq(chain_of(adapter_chain(:sqlite3, :cannot_open)))
      end
    end

    it "matches :missing_directory" do
      Tempfile.create("healthcheck") do |file|
        expect(chain_of(failure(File.join(file.path, "db.sqlite3")))).to eq(chain_of(adapter_chain(:sqlite3, :missing_directory)))
      end
    end
  end
end
