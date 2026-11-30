# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "mongoid"

describe Rack::Healthcheck::Checks::MongoDB do
  let(:mongo_check) { described_class.new("name") }

  describe ".new" do
    it "sets type as DATABASE" do
      expect(mongo_check.type).to eq(Rack::Healthcheck::Type::DATABASE)
    end
  end

  describe "#run" do
    subject(:run_it) { mongo_check.run }

    context "when database is up" do
      let(:connection) { double("mongoid::connection", command: "OK") }

      before do
        allow(Mongoid).to receive(:client).with(any_args) { connection }
      end

      it "sets status to true" do
        run_it

        expect(mongo_check.status).to be_truthy
      end
    end

    context "when the client name is omitted" do
      let(:connection) { double("mongoid::connection", command: "OK") }

      it "checks the :default client" do
        expect(Mongoid).to receive(:client).with(:default) { connection }

        mongo_check.run

        expect(mongo_check.status).to be(true)
      end
    end

    context "when a client name is given" do
      let(:mongo_check) { described_class.new("name", name: :analytics) }
      let(:connection) { double("mongoid::connection", command: "OK") }

      it "checks that client" do
        expect(Mongoid).to receive(:client).with(:analytics) { connection }

        mongo_check.run

        expect(mongo_check.status).to be(true)
      end
    end

    context "when database is down" do
      before do
        allow(Mongoid).to receive(:client).and_raise(StandardError)
      end

      it "sets status to false" do
        run_it

        expect(mongo_check.status).to be_falsy
      end
    end

    it "sets elapsed_time" do
      run_it

      expect(mongo_check.elapsed_time).to_not be_nil
    end
  end

  describe "failure codes" do
    let(:check) { described_class.new("name") }

    def self.unauthorized
      user = Mongo::Auth::User.new(user: "user", password: "secret", auth_source: "admin")
      Mongo::Auth::Unauthorized.new(user, used_mechanism: "SCRAM-SHA-256")
    end

    it_behaves_like "an error code hook",
                    -> { described_class.new("name") },
                    { Mongo::Error::NoServerAvailable.new(Mongo::ServerSelector.get(mode: :primary_preferred)) => :connection_error,
                      Mongo::Error::SocketError.new("x") => :connection_error,
                      Mongo::Error::ConnectionPerished.new("x") => :connection_error,
                      Mongo::Error::NoSRVRecords.new("x") => :connection_error,
                      Errno::ECONNREFUSED.new => :connection_error,
                      Mongo::Error::SocketTimeoutError.new("x") => :timeout, Mongo::Error::TimeoutError.new("x") => :timeout,
                      Mongo::Error::ServerTimeoutError.new => :timeout,
                      Mongo::Error::ConnectionCheckOutTimeout.new("x", address: "127.0.0.1:27017") => :timeout,
                      Mongo::Error::InvalidURI.new("x", "details") => :misconfigured,
                      Mongo::Error::InvalidAddress.new("x") => :misconfigured,
                      Mongo::Error::InvalidConfigOption.new("x") => :misconfigured,
                      Mongo::Auth::InvalidMechanism.new(:nope) => :misconfigured,
                      Mongo::Error::MissingPassword.new("x") => :misconfigured,
                      Mongoid::Errors::NoClientConfig.new("x") => :misconfigured,
                      Mongoid::Errors::NoClientsConfig.new => :misconfigured,
                      Mongoid::Errors::NoDefaultClient.new(["x"]) => :misconfigured,
                      Mongo::Error::PoolClosedError.new("127.0.0.1:27017", nil) => nil,
                      LoadError.new => :misconfigured,
                      unauthorized => nil,
                      Mongo::Error::CredentialCheckError.new("x") => nil,
                      Mongo::Error::InvalidServerAuthResponse.new("x") => nil,
                      Mongo::Error::OperationFailure.new("[13:Unauthorized]: requires authentication") => nil,
                      Mongo::Error::AuthError.new("x") => nil,
                      ArgumentError.new => nil, RuntimeError.new => nil }

    {
      "a login rejected after a server that was unreachable" =>
        [[unauthorized, Mongo::Error::SocketError, Errno::ECONNREFUSED], nil],
      "a login rejected under a connection error" =>
        [[Mongo::Error::SocketError, unauthorized], nil],
      "a credential check failure under a connection error" =>
        [[Mongo::Error::SocketError, Mongo::Error::CredentialCheckError.new("x")], nil],
      "an invalid server auth response under a connection error" =>
        [[Mongo::Error::SocketError, Mongo::Error::InvalidServerAuthResponse.new("x")], nil],
      "a socket timeout under a driver error" =>
        [[Mongo::Error::OperationFailure.new("x"), Mongo::Error::SocketTimeoutError, Errno::ETIMEDOUT], :timeout],
      "a refused connection under the driver error" =>
        [[Mongo::Error::SocketError, Errno::ECONNREFUSED], :connection_error]
    }.each do |label, (classes, code)|
      it "maps #{label} to #{code.inspect}" do
        expect(check.send(:error_code_for, chained(*classes))).to eq(code)
      end
    end

    def code_for(config = {})
      probe = described_class.new("name", config)
      probe.run
      [probe.status, probe.public_diagnostics]
    end

    it "reports a missing mongoid gem as misconfigured, even though the hook cannot resolve the client constants" do
      hide_const("Mongo")
      hide_const("Mongoid")
      probe = described_class.new("name")
      allow(probe).to receive(:require).with("mongoid").and_raise(LoadError, "cannot load such file -- mongoid")
      probe.run

      expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
    end

    it "keeps required/optional decisions: a failed optional check still reports its code" do
      allow(Mongoid).to receive(:client).and_raise(Mongo::Error::SocketError, "x")
      probe = described_class.new("name", { optional: true })
      probe.run

      expect([probe.status, probe.keep_in_pool?, probe.public_diagnostics]).to eq([false, true, { error_code: :connection_error }])
    end

    it "publishes nothing but the code" do
      allow(Mongoid).to receive(:client).and_raise(Mongo::Error::SocketError, "connect to db.internal.example:27017 failed")

      expect(code_for).to eq([false, { error_code: :connection_error }])
    end
  end
end
