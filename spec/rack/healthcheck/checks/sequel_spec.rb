# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "sequel"
require "pg"
require "socket"

describe Rack::Healthcheck::Checks::Sequel do
  let(:config) { { url: "postgres://user:secret@127.0.0.1:5432/db" } }
  let(:sequel_check) { described_class.new("name", config) }
  let(:db) { double(get: 2) }

  describe ".new" do
    it "sets type as DATABASE" do
      expect(sequel_check.type).to eq(Rack::Healthcheck::Type::DATABASE)
    end
  end

  describe "#run" do
    subject(:run_it) { sequel_check.run }

    context "when the database is up" do
      before { allow(Sequel).to receive(:connect).with(config[:url]).and_yield(db) }

      it "sets status to true" do
        run_it

        expect(sequel_check.status).to be_truthy
      end
    end

    context "when the database is down" do
      before { allow(Sequel).to receive(:connect).and_raise(Sequel::DatabaseConnectionError) }

      it "sets status to false" do
        run_it

        expect(sequel_check.status).to be_falsy
      end
    end

    it "sets elapsed_time" do
      allow(Sequel).to receive(:connect).and_yield(db)

      run_it

      expect(sequel_check.elapsed_time).to_not be_nil
    end
  end

  describe "application-owned configuration" do
    def result_for(config)
      check = described_class.new("name", config)
      check.run
      [check.status, check.public_diagnostics]
    end

    it "rejects a duck-typed client without running its query" do
      fake = Object.new
      def fake.get(*) = raise("must not call get")

      expect(result_for(client: fake)).to eq([false, { error_code: :misconfigured }])
    end

    it "rejects client and url together" do
      client = Sequel.mock(pool_class: :threaded)

      expect(result_for(client: client, url: "mock://")).to eq([false, { error_code: :misconfigured }])
      expect(client.sqls).to be_empty
    end

    it "keeps using the url when client is nil" do
      expect(result_for(client: nil, url: "mock://")).to eq([true, {}])
    end

    it "borrows the client when url is nil" do
      expect(result_for(client: Sequel.mock(pool_class: :threaded), url: nil)).to eq([true, {}])
    end

    it "keeps Sequel's read routing for a sharded database" do
      client = Sequel.mock(pool_class: :sharded_timed_queue, servers: { read_only: {} })

      expect(result_for(client: client)).to eq([true, {}])
      expect(client.sqls).to contain_exactly(a_string_ending_with(" -- read_only"))
    end

    it "does not disconnect an application database when its query fails" do
      client = Sequel.mock(pool_class: :threaded, fetch: ->(*) { raise Sequel::DatabaseDisconnectError, "lost connection" })
      expect(client).not_to receive(:disconnect)

      expect(result_for(client: client)).to eq([false, { error_code: :connection_error }])
    end

    { single: {}, sharded_single: { servers: { replica: {} } } }.each do |pool_class, options|
      it "rejects the #{pool_class} pool without using it" do
        client = Sequel.mock(**options, pool_class: pool_class)

        expect(result_for(client: client)).to eq([false, { error_code: :misconfigured }])
        expect(client.sqls).to be_empty
      end
    end
  end

  describe "failure codes" do
    def result_for(config)
      check = described_class.new("name", config)
      check.run
      [check.status, check.public_diagnostics]
    end

    it_behaves_like "an error code hook",
                    -> { described_class.new("name", {}) },
                    { Sequel::PoolTimeout.new => :timeout, Timeout::Error.new => :timeout,
                      Sequel::DatabaseDisconnectError.new => :connection_error,
                      Errno::ECONNREFUSED.new => :connection_error,
                      described_class.const_get(:ConfigurationError, false).new => :misconfigured,
                      URI::InvalidURIError.new => :misconfigured, Sequel::AdapterNotFound.new => :misconfigured,
                      LoadError.new => :misconfigured,
                      PG::ConnectionBad.new => nil, PG::InvalidPassword.new => nil,
                      PG::InsufficientPrivilege.new => nil, PG::InvalidAuthorizationSpecification.new => nil,
                      Sequel::DatabaseConnectionError.new => nil, Sequel::DatabaseError.new => nil,
                      Sequel::Error.new => nil, ArgumentError.new => nil, RuntimeError.new => nil }

    context "with the error chains Sequel actually raises" do
      let(:check) { described_class.new("name", {}) }

      {
        "pool exhausted" => [[Sequel::PoolTimeout], :timeout],
        "statement cancelled by the server" => [[Sequel::DatabaseError, PG::QueryCanceled], :timeout],
        "connection lost" => [[Sequel::DatabaseDisconnectError, PG::ConnectionBad], nil],
        "connection lost on the socket" => [[Sequel::DatabaseDisconnectError, Errno::ECONNRESET], :connection_error],
        "connect failure (refused, DNS, or rejected login alike)" =>
          [[Sequel::DatabaseConnectionError, PG::ConnectionBad], nil],
        "bad adapter" => [[Sequel::AdapterNotFound], :misconfigured],
        "malformed url" => [[URI::InvalidURIError], :misconfigured],
        "permission denied" => [[Sequel::DatabaseError, PG::InsufficientPrivilege], nil],
        "bad SQL" => [[Sequel::DatabaseError, PG::UndefinedColumn], nil]
      }.each do |label, (classes, code)|
        it "maps #{label} to #{code.inspect}" do
          expect(check.send(:error_code_for, chained(*classes))).to eq(code)
        end
      end
    end

    # Wrapped Sequel and driver exceptions, several links deep. The code comes from the cause walk, and a withheld
    # error anywhere in the chain beats whatever the wrappers around it would mean.
    context "with nested causes" do
      let(:check) { described_class.new("name", {}) }

      {
        "a statement cancelled under two Sequel wrappers" =>
          [[Sequel::DatabaseError, Sequel::DatabaseError, PG::QueryCanceled], :timeout],
        "a pool timeout caused by a Ruby timeout" => [[Sequel::PoolTimeout, Timeout::Error], :timeout],
        "a connect timeout raised by Ruby under the driver error" =>
          [[Sequel::DatabaseConnectionError, Timeout::Error], :timeout],
        "a refused socket under the Sequel error, without the driver error" =>
          [[Sequel::DatabaseConnectionError, Errno::ECONNREFUSED], :connection_error],
        "an unresolvable host under the Sequel error, without the driver error" =>
          [[Sequel::DatabaseConnectionError, Socket::ResolutionError], :connection_error],
        "a dropped connection with a reset socket below the driver error" =>
          [[Sequel::DatabaseDisconnectError, PG::UnableToSend, Errno::ECONNRESET], :connection_error],
        "a dropped connection the driver could not send on" =>
          [[Sequel::DatabaseDisconnectError, PG::UnableToSend], :connection_error]
      }.each do |label, (classes, code)|
        it "maps #{label} to #{code.inspect}" do
          expect(check.send(:error_code_for, chained(*classes))).to eq(code)
        end
      end
    end

    context "with nested causes that are no connectivity problem" do
      let(:check) { described_class.new("name", {}) }

      {
        "an adapter Sequel cannot load" => [[Sequel::AdapterNotFound, LoadError], :misconfigured],
        "a driver that cannot be loaded below a connection error" =>
          [[Sequel::DatabaseConnectionError, LoadError], :misconfigured],
        "a url error wrapped by Sequel" => [[Sequel::Error, URI::InvalidURIError], :misconfigured],
        "a serialization failure" => [[Sequel::SerializationFailure, PG::TRSerializationFailure], nil],
        "a syntax error" => [[Sequel::DatabaseError, PG::SyntaxError], nil],
        "an unrelated error wrapped by Sequel" => [[Sequel::DatabaseError, RuntimeError], nil],
        "a rejected password" => [[Sequel::DatabaseConnectionError, PG::InvalidPassword], nil],
        "a rejected login" => [[Sequel::DatabaseConnectionError, PG::InvalidAuthorizationSpecification], nil],
        "a timeout wrapped around a missing privilege" =>
          [[Sequel::DatabaseError, Timeout::Error, PG::InsufficientPrivilege], nil],
        "a refusal wrapped around a rejected login" =>
          [[Sequel::DatabaseConnectionError, Errno::ECONNREFUSED, PG::InvalidAuthorizationSpecification], nil],
        "a connect failure under a Ruby timeout" =>
          [[Sequel::DatabaseConnectionError, Timeout::Error, PG::ConnectionBad], nil]
      }.each do |label, (classes, code)|
        it "maps #{label} to #{code.inspect}" do
          expect(check.send(:error_code_for, chained(*classes))).to eq(code)
        end
      end
    end

    context "with errors that Sequel wraps" do
      let(:check) { described_class.new("name", {}) }

      {
        "a refused socket" => [Sequel::DatabaseConnectionError, Errno::ECONNREFUSED.new, :connection_error],
        "a cancelled statement" => [Sequel::DatabaseError, PG::QueryCanceled.new("private context"), :timeout],
        "a rejected password" => [Sequel::DatabaseConnectionError, PG::InvalidPassword.new("private context"), nil]
      }.each do |label, (sequel_class, driver_error, code)|
        it "follows #{label} that only Sequel's wrapped_exception records" do
          expect(check.send(:error_code_for, sequel_wrapping(sequel_class, driver_error))).to eq(code)
        end
      end
    end

    it "reports a missing sequel gem as misconfigured, even though the client constants are gone" do
      hide_const("PG")
      hide_const("Sequel")
      check = described_class.new("name", config)
      allow(check).to receive(:require).with("sequel").and_raise(LoadError, "cannot load such file -- sequel")
      check.run

      expect([check.status, check.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
    end

    # The pg gem is optional (another adapter may be in use): the hook must work with PG hidden, and keep every
    # class it can still resolve. Called directly, because Base#check would hide an error in the hook itself.
    context "when the driver constants are not loaded" do
      let(:check) { described_class.new("name", {}) }

      it "still maps Sequel's own classes when PG is missing" do
        hide_const("PG")

        expect(check.send(:error_code_for, Sequel::PoolTimeout.new)).to eq(:timeout)
        expect(check.send(:error_code_for, Sequel::DatabaseDisconnectError.new)).to eq(:connection_error)
        expect(check.send(:error_code_for, Sequel::AdapterNotFound.new)).to eq(:misconfigured)
        expect(check.send(:error_code_for, RuntimeError.new)).to be_nil
      end

      it "still maps the Ruby and URI classes when Sequel and PG are both missing" do
        hide_const("PG")
        hide_const("Sequel")

        expect(check.send(:error_code_for, Timeout::Error.new)).to eq(:timeout)
        expect(check.send(:error_code_for, URI::InvalidURIError.new)).to eq(:misconfigured)
        expect(check.send(:error_code_for, RuntimeError.new)).to be_nil
      end
    end

    context "with a connection given as an options Hash" do
      it "passes the Hash to Sequel unchanged and is healthy when the database answers" do
        options = { adapter: "postgres", host: "127.0.0.1", database: "db" }
        allow(Sequel).to receive(:connect).with(options).and_yield(db)
        check = described_class.new("name", { url: options })
        check.run

        expect([check.status, check.public_diagnostics]).to eq([true, {}])
      end

      [{}, { host: "127.0.0.1", database: "db" }].each do |options|
        it "reports misconfigured for the Hash #{options.inspect}, which names no adapter" do
          expect(result_for(url: options)).to eq([false, { error_code: :misconfigured }])
        end
      end

      it "does not parse a jdbc: string as a URI" do
        jdbc = "jdbc:postgresql://127.0.0.1/db?currentSchema=\u00E9"
        allow(Sequel).to receive(:connect).with(jdbc).and_yield(db)

        expect(result_for(url: jdbc)).to eq([true, {}])
      end
    end

    it "reports a failure it does not recognise without a code" do
      allow(Sequel).to receive(:connect).and_raise(RuntimeError, "boom")
      check = described_class.new("name", config)
      check.run

      expect([check.status, check.public_diagnostics]).to eq([false, {}])
    end

    it "does not call a stray ArgumentError from the query a misconfiguration" do
      allow(Sequel).to receive(:connect).and_raise(ArgumentError, "bug elsewhere")
      check = described_class.new("name", config)
      check.run

      expect(check.public_diagnostics).to eq({})
    end

    it "publishes nothing of the failure but the code" do
      cause = chained(Sequel::DatabaseConnectionError, Errno::ECONNREFUSED.new("db.internal:5432 for app-user"))
      allow(Sequel).to receive(:connect).and_raise(cause)
      check = described_class.new("name", { url: "postgres://app-user:s3cret-pw@db.internal:5432/app_db" })
      check.run

      expect(check.public_diagnostics).to eq({ error_code: :connection_error })
      ["s3cret-pw", "app-user", "db.internal", "5432", "app_db"].each do |secret|
        expect(check.public_diagnostics.to_s).not_to include(secret)
      end
    end

    context "with a real Sequel connection" do
      def closed_port
        TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
      end

      it "publishes no code for a refused connection: the driver cannot tell it from a rejected login" do
        expect(result_for(url: "postgres://user:secret@127.0.0.1:#{closed_port}/db")).to eq([false, {}])
      end

      it "reports misconfigured for an adapter that does not exist" do
        expect(result_for(url: "nosuchadapter://user:secret@127.0.0.1/db"))
          .to eq([false, { error_code: :misconfigured }])
      end

      it "reports misconfigured for a url that cannot be parsed" do
        expect(result_for(url: "postgres://user:secret@host with space/db"))
          .to eq([false, { error_code: :misconfigured }])
      end

      [nil, "", "   ", "mydatabase.com", "127.0.0.1:5432/db", 42, %w[postgres://127.0.0.1/db]].each do |url|
        it "reports misconfigured for the url #{url.inspect}" do
          expect(result_for(url: url)).to eq([false, { error_code: :misconfigured }])
        end
      end

      it "never puts the url or the driver message in the published code" do
        _status, diagnostics = result_for(url: "postgres://user:secret@127.0.0.1:#{closed_port}/db")

        expect(diagnostics.to_s).not_to match(/secret|127\.0\.0\.1/)
      end
    end
  end
end
