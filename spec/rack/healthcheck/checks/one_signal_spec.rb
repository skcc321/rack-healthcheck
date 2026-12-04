# frozen_string_literal: true

require "spec_helper"
require "one_signal"

describe Rack::Healthcheck::Checks::OneSignal do
  let(:config) { { app_id: "test-app" } }
  let(:check) { described_class.new("OneSignal", config) }

  def chain(outer, inner)
    raise inner
  rescue StandardError
    begin
      raise outer
    rescue StandardError => error
      error
    end
  end

  describe ".new" do
    it "keeps its type, optional flag and url" do
      configured = described_class.new("name", { app_id: "id", optional: true, url: "https://example.test" })

      expect([configured.type, configured.optional, configured.url])
        .to eq([Rack::Healthcheck::Type::EXTERNAL_SERVICE, true, "https://example.test"])
    end
  end

  describe "#run" do
    it "calls OneSignal::App.get with the configured app ID" do
      allow(OneSignal::App).to receive(:get).and_return(double("response"))

      check.run

      expect(OneSignal::App).to have_received(:get).with(id: "test-app")
      expect([check.status, check.public_diagnostics]).to eq([true, {}])
    end

    it "reports an unrecognised failure without a code" do
      allow(OneSignal::App).to receive(:get).and_raise("boom")

      check.run

      expect([check.status, check.public_diagnostics]).to eq([false, {}])
    end

    it "does not load the gem when the application already defines OneSignal::App" do
      hide_const("OneSignal")
      stub_const("OneSignal::App", double("application's own app", get: {}))
      allow(check).to receive(:require).and_raise(LoadError)

      check.run

      expect([check.status, check.public_diagnostics]).to eq([true, {}])
      expect(check).not_to have_received(:require)
    end
  end

  # The classes the one_signal 1.2 gem and Net::HTTP raise; see one_signal_server_spec.rb for the real chains.
  it_behaves_like "an error code hook", -> { described_class.new("name", { app_id: "x" }) }, {
    Net::OpenTimeout.new => :timeout,
    Errno::ECONNREFUSED.new => :connection_error,
    Errno::EHOSTUNREACH.new => :connection_error,
    Errno::ENETUNREACH.new => :connection_error,
    SocketError.new("getaddrinfo") => :connection_error,
    URI::InvalidURIError.new => :misconfigured,
    LoadError.new => :misconfigured,
    OneSignal::OneSignalError.new(message: "denied", http_status: "403", http_body: "") => nil,
    OneSignal::OneSignalError.new(message: "gone", http_status: "503", http_body: "") => nil,
    Net::ReadTimeout.new => nil,
    Net::WriteTimeout.new => nil,
    Net::HTTPBadResponse.new => nil,
    EOFError.new => nil,
    Errno::ECONNRESET.new => nil,
    Errno::EPIPE.new => nil,
    Errno::ECONNABORTED.new => nil,
    Net::HTTPClientException.new("407 Proxy Authentication Required", nil) => nil,
    Net::HTTPFatalError.new("502 Bad Gateway", nil) => nil,
    Net::HTTPRetriableError.new("302 Found", nil) => nil,
    OpenSSL::SSL::SSLError.new => nil,
    ArgumentError.new => nil
  }

  it "withholds a withheld failure wrapped in a connection failure" do
    wrapped = chain(Errno::ECONNREFUSED.new, OneSignal::OneSignalError.new(message: "denied", http_status: "401"))

    expect(check.send(:error_code_for, wrapped)).to be_nil
  end

  it "withholds a read timeout wrapped in an opening timeout" do
    expect(check.send(:error_code_for, chain(Net::OpenTimeout.new, Net::ReadTimeout.new))).to be_nil
  end
end
