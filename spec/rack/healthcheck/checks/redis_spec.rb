# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "redis"
require "socket"
require_relative "../../../support/fake_redis_server"

describe Rack::Healthcheck::Checks::Redis do
  include FakeRedisServer

  let(:config) { {} }
  let(:redis_check) { described_class.new("name", config) }
  let(:connection) { double(info: true, close: nil) }

  describe ".new" do
    it "sets type as CACHE" do
      expect(redis_check.type).to eq(Rack::Healthcheck::Type::CACHE)
    end
  end

  describe "#run" do
    subject(:run_it) { redis_check.run }

    before do
      allow(Redis).to receive(:new).and_return(connection)
    end

    context "when redis server is available" do
      it "sets status to true" do
        run_it

        expect(redis_check.status).to be_truthy
      end

      it "does not pass healthcheck options to Redis" do
        config[:optional] = true

        run_it

        expect(Redis).to have_received(:new).with({})
      end

      it "closes the connection" do
        run_it

        expect(connection).to have_received(:close)
      end
    end

    context "when redis server is down" do
      before do
        allow(connection).to receive(:info).and_raise(StandardError)
      end

      it "sets status to false" do
        run_it

        expect(redis_check.status).to be_falsy
      end

      it "still closes the connection" do
        run_it

        expect(connection).to have_received(:info).ordered
        expect(connection).to have_received(:close).ordered
      end
    end

    it "sets elapsed_time" do
      run_it

      expect(redis_check.elapsed_time).to_not be_nil
    end
  end

  describe "failure codes" do
    # Errors as redis-rb 6 raises them: each wrapper has the lower-level error as its cause.
    def chained(first, *rest)
      return first.new("private context") if rest.empty?

      inner = chained(*rest)
      begin
        raise inner
      rescue StandardError
        begin
          raise first, "private context"
        rescue StandardError => e
          e
        end
      end
    end

    def code_for(config)
      check = described_class.new("name", config)
      check.run
      [check.status, check.public_diagnostics]
    end

    it_behaves_like "an error code hook",
                    -> { described_class.new("name", {}) },
                    { RedisClient::ReadTimeoutError.new => :timeout, Redis::TimeoutError.new => :timeout,
                      RedisClient::CannotConnectError.new => :connection_error, Redis::CannotConnectError.new => :connection_error,
                      Errno::ECONNREFUSED.new => :connection_error, described_class.const_get(:ConfigurationError, false).new => :misconfigured,
                      LoadError.new => :misconfigured, ArgumentError.new => nil, URI::InvalidURIError.new => nil,
                      RedisClient::CommandError.new => nil, RuntimeError.new => nil }

    context "with the error chains redis-rb actually raises" do
      let(:check) { described_class.new("name", {}) }

      {
        "refused" => [[Redis::CannotConnectError, RedisClient::CannotConnectError, Errno::ECONNREFUSED], :connection_error],
        "no answer" => [[Redis::CannotConnectError, RedisClient::CannotConnectError, RedisClient::ReadTimeoutError], :timeout],
        "read timeout" => [[Redis::TimeoutError, RedisClient::ReadTimeoutError], :timeout],
        "unresolvable host" => [[Redis::CannotConnectError, RedisClient::CannotConnectError, Socket::ResolutionError], :connection_error],
        "dropped connection" => [[Redis::ConnectionError, RedisClient::ConnectionError, Errno::ECONNRESET], :connection_error],
        "wrong password" => [[Redis::CannotConnectError, RedisClient::AuthenticationError], nil],
        "missing permission" => [[Redis::PermissionError, RedisClient::PermissionError], nil]
      }.each do |label, (classes, code)|
        it "maps #{label} to #{code.inspect}" do
          expect(check.send(:error_code_for, chained(*classes))).to eq(code)
        end
      end
    end

    context "with a real client against local sockets" do
      before { allow(Redis).to receive(:new).and_call_original }

      let(:closed_port) { TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] } }

      it "reports a refused connection as connection_error" do
        expect(code_for(host: "127.0.0.1", port: closed_port, timeout: 1, reconnect_attempts: 0)).to eq([false, { error_code: :connection_error }])
      end

      it "reports a server that never answers as timeout" do
        TCPServer.open("127.0.0.1", 0) do |silent|
          expect(code_for(host: "127.0.0.1", port: silent.addr[1], timeout: 0.3, reconnect_attempts: 0)).to eq([false, { error_code: :timeout }])
        end
      end

      it "reports a rejected password with no code, although redis-rb wraps it in a connection error" do
        with_redis_server_replying("-WRONGPASS invalid username-password pair") do |port|
          expect(code_for(host: "127.0.0.1", port: port, password: "wrong", timeout: 1)).to eq([false, {}])
        end
      end

      ["redis://:@:abc", "http://example.test"].each do |url|
        it "reports the unusable url #{url.inspect} as misconfigured" do
          expect(code_for(url: url)).to eq([false, { error_code: :misconfigured }])
        end
      end
    end

    context "with a server that rejects the login" do
      before { allow(Redis).to receive(:new).and_call_original }

      ["-NOAUTH Authentication required.", "-ERR invalid password"].each do |reply|
        it "reports the server reply #{reply.inspect} with no code" do
          with_redis_server_replying(reply) do |port|
            expect(code_for(host: "127.0.0.1", port: port, timeout: 1, reconnect_attempts: 0)).to eq([false, {}])
          end
        end
      end
    end

    it "reports a missing redis gem as misconfigured, even though the hook cannot resolve the client constants" do
      hide_const("RedisClient")
      hide_const("Redis")
      check = described_class.new("name", {})
      allow(check).to receive(:require).with("redis").and_raise(LoadError, "cannot load such file -- redis")
      check.run

      expect([check.status, check.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
    end

    it "reports a failure it does not recognise without a code" do
      connection = double(close: nil)
      allow(connection).to receive(:info).and_raise("boom")
      allow(Redis).to receive(:new).and_return(connection)
      check = described_class.new("name", {})
      check.run

      expect([check.status, check.public_diagnostics]).to eq([false, {}])
    end

    it "does not call a stray ArgumentError from the probe a misconfiguration" do
      connection = double(close: nil)
      allow(connection).to receive(:info).and_raise(ArgumentError, "bug elsewhere")
      allow(Redis).to receive(:new).and_return(connection)
      check = described_class.new("name", {})
      check.run

      expect(check.public_diagnostics).to eq({})
    end
  end
end
