# frozen_string_literal: true

require "spec_helper"
require "active_record"
require "rack/lint"
require "rack/mock"
require "tempfile"
require "tmpdir"

# Runs the ActiveRecord check against a real PostgreSQL (see spec/support/postgres_server.rb) and a real SQLite3
# engine, through ActiveRecord::Base exactly as an application configures it.
describe Rack::Healthcheck::Checks::ActiveRecord, "against real databases" do
  include PostgresServer

  # Outcome of running the check: [status, public_diagnostics].
  def outcome(config = {})
    check = described_class.new("name", config)
    check.run
    [check.status, check.public_diagnostics]
  end

  def connect(database_config, **scope)
    establish = -> { ActiveRecord::Base.establish_connection(database_config) }
    scope.empty? ? establish.call : ActiveRecord::Base.connected_to(**scope, &establish)
  end

  # These examples own ActiveRecord::Base's connection pools: the hook below removes them, nothing is restored.
  after do
    ActiveRecord::Base.connection_handler.clear_all_connections!(:all)
    ActiveRecord::Base.remove_connection
    ActiveRecord::Base.connected_to(role: :reading, shard: :replica) { ActiveRecord::Base.remove_connection }
  end

  describe "SQLite3 (in-process engine, no server needed)" do
    require "sqlite3"

    it "is healthy for a working database" do
      Dir.mktmpdir do |dir|
        connect({ adapter: "sqlite3", database: File.join(dir, "ok.sqlite3") })

        expect(outcome).to eq([true, {}])
      end
    end

    it "publishes no code when the database path is a directory (SQLite3::CantOpenException may be a permission failure)" do
      Dir.mktmpdir do |dir|
        connect({ adapter: "sqlite3", database: dir })

        expect(outcome).to eq([false, {}])
      end
    end

    it "is misconfigured when the database path lies below a regular file (NoDatabaseError)" do
      Tempfile.create("not-a-dir") do |file|
        connect({ adapter: "sqlite3", database: File.join(file.path, "db.sqlite3") })

        expect(outcome).to eq([false, { error_code: :misconfigured }])
      end
    end

    it "publishes no code for a file that is not a database (unknown failure)" do
      Tempfile.create("garbage") do |file|
        file.write("x" * 4096)
        file.flush
        connect({ adapter: "sqlite3", database: file.path })

        expect(outcome).to eq([false, {}])
      end
    end

    it "is misconfigured when no database is configured at all" do
      ActiveRecord::Base.connection_handler.clear_all_connections!(:all)
      ActiveRecord::Base.remove_connection

      expect(outcome).to eq([false, { error_code: :misconfigured }])
    end

    it "publishes only the code for a failure whose path is a secret" do
      Tempfile.create("not-a-dir") do |file|
        connect({ adapter: "sqlite3", database: File.join(file.path, "secret-directory", "db.sqlite3") })

        expect(outcome).to eq([false, { error_code: :misconfigured }])
      end
    end
  end

  describe "PostgreSQL" do
    next unless postgres_server_configured?

    it "switches the named connection class's role and shard without switching Base" do
      records = stub_const("HealthcheckReportingRecord", Class.new(ActiveRecord::Base) { self.abstract_class = true })
      records.connects_to(shards: { default: { writing: postgres_config }, europe: { reading: postgres_config } })
      connected = true
      scopes = []
      listener = lambda do |*args|
        scopes << [records.current_role, records.current_shard, ActiveRecord::Base.current_role] if args.last[:sql] == "SELECT 1 + 1"
      end

      result = ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
        outcome(connection_class: records, connected_to: { role: :reading, shard: :europe })
      end

      expect(result).to eq([true, {}])
      expect(scopes).to eq([%i[reading europe writing]])
      expect([records.current_role, records.current_shard]).to eq(%i[writing default])
    ensure
      if connected
        records.connected_to(role: :reading, shard: :europe) { records.remove_connection }
        records.remove_connection
      end
    end

    describe "an application-owned abstract class" do
      let(:records) do
        stub_const("HealthcheckReportingRecord", Class.new(ActiveRecord::Base) { self.abstract_class = true })
      end

      before do
        records.establish_connection(postgres_config(pool: 1, checkout_timeout: 0.3,
                                                     variables: { statement_timeout: 1000 }))
      end

      after { records.remove_connection }

      def backend_pid
        records.with_connection { |connection| connection.select_value("SELECT pg_backend_pid()") }
      end

      def detailed_report
        configuration = Rack::Healthcheck::Configuration.new
        configuration.basic_auth = { credentials: "monitor:example" }
        configuration.checks = [described_class.new("Reporting database", connection_class: records)]
        allow(Rack::Healthcheck).to receive(:configuration).and_return(configuration)
        app = ->(_env) { [200, { "content-type" => "text/plain" }, ["host"]] }
        request = Rack::MockRequest.new(Rack::Lint.new(Rack::Healthcheck::Middleware.new(app)))
        request.get("/healthcheck/complete", "HTTP_AUTHORIZATION" => "Basic #{['monitor:example'].pack('m0')}")
      end

      it "rejects a concrete model even when it inherits a healthy pool" do
        model = stub_const("HealthcheckReport", Class.new(records))

        expect(outcome(connection_class: model)).to eq([false, { error_code: :misconfigured }])
      end

      it "reports misconfigured when the class was not set up for role switching" do
        expect(outcome(connection_class: records, connected_to: { role: :reading }))
          .to eq([false, { error_code: :misconfigured }])
      end

      it "returns the selected pool's PostgreSQL session to the application after a successful probe" do
        # The reported check uses a worker. Reacquiring on the application thread cannot reuse a still-held lease.
        pid = backend_pid

        expect(detailed_report.status).to eq(200)
        expect(records.connection_pool.stat).to include(idle: 1, busy: 0, dead: 0)
        expect(backend_pid).to eq(pid)
      end

      it "returns the same session after PostgreSQL cancels a statement" do
        pid = backend_pid
        records.with_connection do |connection|
          # The production query cannot be made to take a predictable time. Substitute only the SQL; let PostgreSQL
          # cancel it and let the real adapter raise and the real pool handle check-in.
          allow(connection).to receive(:select_value).and_call_original
          allow(connection).to receive(:select_value).with("SELECT 1 + 1").and_wrap_original do |select, _sql|
            select.call("SELECT pg_sleep(3) /* private test statement */")
          end
        end

        response = detailed_report
        expect(response.status).to eq(503)
        row = JSON.parse(response.body).fetch("checks").fetch(0)
        expect(row).to include("status" => false, "error_code" => "timeout")
        expect(row.keys).to contain_exactly("name", "type", "status", "optional", "time", "error_code")
        expect(records.connection_pool.stat).to include(idle: 1, busy: 0, dead: 0)
        expect(backend_pid).to eq(pid)
      end

      it "reports pool exhaustion while the application holds the only lease and recovers after check-in" do
        pid = records.with_connection do |connection|
          response = detailed_report
          expect(response.status).to eq(503)
          expect(JSON.parse(response.body).fetch("checks").fetch(0)).to include("error_code" => "timeout")
          connection.select_value("SELECT pg_backend_pid()")
        end

        expect(detailed_report.status).to eq(200)
        expect(backend_pid).to eq(pid)
      end
    end

    it "is healthy for a working login" do
      connect(postgres_config)

      expect(outcome).to eq([true, {}])
    end

    it "is a timeout when the pool has no free connection" do
      connect(postgres_config(pool: 1, checkout_timeout: 0.3))

      hold_connection { expect(outcome).to eq([false, { error_code: :timeout }]) }
    end

    # Withheld: libpq reports all of these with one class chain, so they cannot be told from a rejected login.
    {
      "a wrong password" => -> { { password: "wrong-#{SecureRandom.hex(4)}" } },
      "an unknown user" => -> { { username: "nobody_#{SecureRandom.hex(4)}" } },
      "a missing database" => -> { { database: "missing_#{SecureRandom.hex(4)}" } },
      "a refused connection" => -> { { host: "127.0.0.1", port: closed_port } },
      "an unresolvable host" => -> { { host: "nonexistent.invalid" } },
      "an invalid option" => -> { { sslmode: "bogus" } }
    }.each do |label, overrides|
      it "publishes no code for #{label}" do
        connect(postgres_config(**instance_exec(&overrides)))

        expect(outcome).to eq([false, {}])
      end
    end

    it "publishes no code for a listener that is not PostgreSQL" do
      port, stop = http_listener
      connect(postgres_config(host: "127.0.0.1", port: port))

      expect(outcome).to eq([false, {}])
    ensure
      stop&.call
    end

    it "publishes no code for a server that never answers (connect_timeout)" do
      port, stop = silent_listener
      connect(postgres_config(host: "127.0.0.1", port: port, connect_timeout: 1))

      expect(outcome).to eq([false, {}])
    ensure
      stop&.call
    end

    # ActiveRecord chooses between NoDatabaseError and DatabaseConnectionError by searching the driver's message for
    # the database name, user or host, so the raw chain differs from the one for the postgres database. The check
    # publishes no code for any of them.
    describe "a database other than postgres" do
      {
        "a wrong password" => [-> { { password: "wrong-#{SecureRandom.hex(4)}" } },
                               %w[ActiveRecord::DatabaseConnectionError PG::ConnectionBad]],
        "a refused connection" => [-> { { host: "127.0.0.1", port: closed_port } },
                                   %w[ActiveRecord::DatabaseConnectionError PG::ConnectionBad]],
        "an unresolvable host" => [-> { { host: "nonexistent.invalid" } },
                                   %w[ActiveRecord::DatabaseConnectionError PG::ConnectionBad]],
        "a wrong password for a user named like the database" =>
          [-> { { database: ENV.fetch("POSTGRES_TEST_USER"), password: "wrong-#{SecureRandom.hex(4)}" } },
           %w[ActiveRecord::NoDatabaseError PG::ConnectionBad]]
      }.each do |label, (overrides, chain)|
        it "publishes no code for #{label}" do
          config = postgres_config(database: "template1", **instance_exec(&overrides))
          connect(config)

          expect([failure_from(config).then { |error| chain_of(error).map(&:name) }, outcome]).to eq([chain, [false, {}]])
        end
      end
    end

    describe "classifying the errors the server really raises" do
      let(:check) { described_class.new("name") }

      def code_for(error) = check.send(:error_code_for, error)

      it "maps a statement_timeout (QueryCanceled <- PG::QueryCanceled) to timeout" do
        error = failure_from(postgres_config(variables: { statement_timeout: 200 }), "SELECT pg_sleep(2)")

        expect([chain_of(error), code_for(error)]).to eq([[ActiveRecord::QueryCanceled, PG::QueryCanceled], :timeout])
      end

      it "maps a lock_timeout (LockWaitTimeout <- PG::LockNotAvailable) to timeout" do
        with_locked_table do |config, sql|
          error = failure_from(config, sql)

          expect([error.class, code_for(error)]).to eq([ActiveRecord::LockWaitTimeout, :timeout])
        end
      end

      it "maps a pool timeout (no cause) to timeout" do
        connect(postgres_config(pool: 1, checkout_timeout: 0.3))
        error = hold_connection do
          ActiveRecord::Base.with_connection { nil }
        rescue ActiveRecord::ConnectionTimeoutError => e
          e
        end

        expect(code_for(error)).to eq(:timeout)
      end

      it "withholds a real insufficient-privilege failure" do
        role = "healthcheck_nopriv_#{SecureRandom.hex(4)}"
        password = SecureRandom.hex(8)
        admin = Class.new(ActiveRecord::Base) { def self.name = "PrivilegeSpecAdmin" }
        admin.establish_connection(postgres_config)
        admin.with_connection { |c| c.execute("CREATE ROLE #{role} LOGIN PASSWORD '#{password}'") }
        error = failure_from(postgres_config(username: role, password: password), "SELECT * FROM pg_authid")

        expect([chain_of(error).last, code_for(error)]).to eq([PG::InsufficientPrivilege, nil])
      ensure
        admin&.with_connection { |c| c.execute("DROP ROLE IF EXISTS #{role}") } if role
        admin&.remove_connection
      end

      it "gives no code for a real SQL syntax error (unknown failure)" do
        error = failure_from(postgres_config, "SELEC 1")

        expect(code_for(error)).to be_nil
      end

      it "only ever answers with a vocabulary code or nil" do
        errors = [failure_from(postgres_config(host: "127.0.0.1", port: closed_port)),
                  failure_from(postgres_config(database: "missing_#{SecureRandom.hex(4)}")),
                  failure_from(postgres_config, "SELEC 1"),
                  failure_from(postgres_config(adapter: "nope"))]

        expect(errors.map { |error| code_for(error) } - [nil] - Rack::Healthcheck::Checks::ErrorCode::CODES).to be_empty
      end
    end

    describe "connected_to" do
      it "checks the pool of the configured role and shard" do
        connect(postgres_config, role: :reading, shard: :replica)

        expect(outcome(connected_to: { role: :reading, shard: :replica })).to eq([true, {}])
      end

      it "is misconfigured for a shard that has no pool" do
        connect(postgres_config)

        expect(outcome(connected_to: { role: :writing, shard: :missing })).to eq([false, { error_code: :misconfigured }])
      end

      it "is misconfigured for a role that has no pool" do
        connect(postgres_config)

        expect(outcome(connected_to: { role: :ghost })).to eq([false, { error_code: :misconfigured }])
      end

      it "judges the role it is told to, not the default one" do
        connect(postgres_config)
        connect(postgres_config(host: "127.0.0.1", port: closed_port), role: :reading, shard: :replica)

        expect([outcome, outcome(connected_to: { role: :reading, shard: :replica })])
          .to eq([[true, {}], [false, {}]])
      end

      it "runs the probe on the pool of the role, so a pool timeout there is a timeout" do
        connect(postgres_config)
        connect(postgres_config(pool: 1, checkout_timeout: 0.3), role: :reading, shard: :replica)
        reading = ->(&probe) { ActiveRecord::Base.connected_to(role: :reading, shard: :replica) { ActiveRecord::Base.with_connection(&probe) } }

        hold_connection(reading) do
          expect([outcome, outcome(connected_to: { role: :reading, shard: :replica })])
            .to eq([[true, {}], [false, { error_code: :timeout }]])
        end
      end
    end
  end
end
