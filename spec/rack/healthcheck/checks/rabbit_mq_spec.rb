# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "bunny"

describe Rack::Healthcheck::Checks::RabbitMQ do
  let(:rabbit_check) { described_class.new("name", {}) }
  let(:connection) { double(start: true, open?: true, close: true) }

  describe ".new" do
    it "sets type as MESSAGING" do
      expect(rabbit_check.type).to eq(Rack::Healthcheck::Type::MESSAGING)
    end
  end

  describe "#run" do
    subject(:run_it) { rabbit_check.run }

    before do
      allow(Bunny).to receive(:new).with(any_args).and_return(connection)
    end

    context "when rabbit server is available" do
      it "sets status to true" do
        run_it

        expect(rabbit_check.status).to be_truthy
      end
    end

    context "when rabbit server is down" do
      before do
        allow(connection).to receive(:start).and_raise(Bunny::AuthenticationFailureError)
      end

      it "sets status to false" do
        run_it

        expect(rabbit_check.status).to be_falsy
      end
    end

    # With automatically_recover: false, Bunny#start does not raise when the broker refuses the virtual host
    # (missing, or no access for the user): it returns with the connection closed.
    context "when the broker refuses the virtual host and start returns a closed connection" do
      let(:connection) { double(start: true, open?: false, close: true) }

      it "sets status to false" do
        run_it

        expect(rabbit_check.status).to eq(false)
      end

      it "reports what happened, without the vhost or credentials" do
        run_it

        expect(rabbit_check.details).to eq("RabbitMQ connection is not open after start " \
                                           "(for example, the virtual host is missing or access was refused)")
      end

      it "publishes no error code" do
        run_it

        expect(rabbit_check.public_diagnostics).to eq({})
      end

      it "still closes the connection" do
        run_it

        expect(connection).to have_received(:close)
      end

      it "fails a required check out of the pool" do
        run_it

        expect(rabbit_check.keep_in_pool?).to eq(false)
      end
    end

    context "when the broker accepts the connection" do
      it "checks that the connection is open before closing it" do
        run_it

        expect(connection).to have_received(:open?).ordered
        expect(connection).to have_received(:close).ordered
      end
    end

    it "sets elapsed_time" do
      run_it

      expect(rabbit_check.elapsed_time).to_not be_nil
    end
  end

  describe "failure codes" do
    let(:check) { described_class.new("name", {}) }

    it_behaves_like "an error code hook",
                    -> { described_class.new("name", {}) },
                    { Bunny::TCPConnectionFailedForAllHosts.new => :connection_error,
                      Bunny::HostListDepleted.new => :connection_error, Bunny::NetworkFailure.new("x", nil) => :connection_error,
                      AMQ::Protocol::EmptyResponseError.new => :connection_error, Bunny::ConnectionTimeout.new => :timeout,
                      Bunny::ClientTimeout.new => :timeout, Errno::ECONNREFUSED.new => :connection_error,
                      Bunny::MissingTLSCertificateFile.new => :misconfigured, Bunny::MissingTLSKeyFile.new => :misconfigured,
                      OpenSSL::X509::CertificateError.new => :misconfigured, OpenSSL::PKey::PKeyError.new => :misconfigured,
                      Bunny::ConnectionForced.new("x", nil, nil) => :connection_error,
                      OpenSSL::SSL::SSLError.new => :connection_error, AMQ::Protocol::FrameTypeError.new([:method]) => :connection_error,
                      LoadError.new => :misconfigured,
                      described_class.const_get(:ConfigurationError, false).new => :misconfigured,
                      Bunny::AuthenticationFailureError.new("u", "/", 3) => nil,
                      Bunny::PossibleAuthenticationFailureError.new("u", "/", 3) => nil,
                      Bunny::NotAllowedError.new("x", nil) => nil, Bunny::AccessRefused.new("x", nil, nil) => nil,
                      ArgumentError.new => nil, RuntimeError.new => nil }

    {
      "refused" => [[Bunny::TCPConnectionFailedForAllHosts, Bunny::HostListDepleted, Bunny::TCPConnectionFailed,
                     Errno::ECONNREFUSED], :connection_error],
      "unresolvable host" => [[Bunny::TCPConnectionFailedForAllHosts, Bunny::HostListDepleted, Bunny::TCPConnectionFailed,
                               Socket::ResolutionError], :connection_error],
      "connect timeout" => [[Bunny::TCPConnectionFailedForAllHosts, Bunny::HostListDepleted, Bunny::TCPConnectionFailed,
                             Bunny::ClientTimeout, Errno::ETIMEDOUT], :timeout],
      "wrong password after a host that refused (the order Bunny raises it in)" =>
        [[Bunny::AuthenticationFailureError.new("u", "/", 3), Bunny::TCPConnectionFailed, Errno::ECONNREFUSED], nil],
      "wrong password wrapped in a connection error" =>
        [[Bunny::TCPConnectionFailed, Bunny::AuthenticationFailureError.new("u", "/", 3)], nil]
    }.each do |label, (classes, code)|
      it "maps #{label} to #{code.inspect}" do
        expect(check.send(:error_code_for, chained(*classes))).to eq(code)
      end
    end

    def code_for(config)
      probe = described_class.new("name", config)
      probe.run
      [probe.status, probe.public_diagnostics]
    end

    it "reports a bad option rejected by Bunny.new as misconfigured and a stray ArgumentError from start as no code" do
      allow(Bunny).to receive(:new).and_raise(ArgumentError, "bad option")
      expect(code_for({})).to eq([false, { error_code: :misconfigured }])

      connection = double(close: nil)
      allow(connection).to receive(:start).and_raise(ArgumentError, "bug elsewhere")
      allow(Bunny).to receive(:new).and_return(connection)
      expect(code_for({})).to eq([false, {}])
    end

    it "reports a missing bunny gem as misconfigured, even though the hook cannot resolve the client constants" do
      hide_const("Bunny")
      hide_const("AMQ")
      probe = described_class.new("name", {})
      allow(probe).to receive(:require).with("bunny").and_raise(LoadError, "cannot load such file -- bunny")
      probe.run

      expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
    end

    it "keeps required/optional decisions: a failed optional check still reports its code" do
      allow(Bunny).to receive(:new).and_raise(Bunny::TCPConnectionFailedForAllHosts)
      probe = described_class.new("name", { optional: true })
      probe.run

      expect([probe.status, probe.keep_in_pool?, probe.public_diagnostics]).to eq([false, true, { error_code: :connection_error }])
    end
  end
end
