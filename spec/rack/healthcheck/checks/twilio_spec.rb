# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "twilio-ruby"
require "faraday"

describe Rack::Healthcheck::Checks::Twilio do
  let(:config) { { account_sid: "ACtest", auth_token: "token" } }
  let(:twilio_check) { described_class.new("name", config) }
  let(:client) { double("twilio client", messages: messages) }
  let(:messages) { double("messages", list: []) }

  def outcome(check)
    check.run
    [check.status, check.public_diagnostics]
  end

  describe ".new" do
    it "sets type as EXTERNAL_SERVICE" do
      expect(twilio_check.type).to eq(Rack::Healthcheck::Type::EXTERNAL_SERVICE)
    end
  end

  describe "#run" do
    before { allow(Twilio::REST::Client).to receive(:new).and_return(client) }

    it "sets status to true and publishes no code when Twilio answers" do
      expect(outcome(twilio_check)).to eq([true, {}])
    end

    it "lists one message with the configured credentials" do
      twilio_check.run

      expect(Twilio::REST::Client).to have_received(:new).with("ACtest", "token")
      expect(messages).to have_received(:list).with(limit: 1)
    end

    it "reports a failure it does not recognise without a code" do
      allow(messages).to receive(:list).and_raise("boom")

      expect(outcome(twilio_check)).to eq([false, {}])
    end

    it "reports a missing twilio-ruby gem as misconfigured, even though the hook cannot resolve the client constants" do
      hide_const("Twilio")
      hide_const("Faraday")
      allow(twilio_check).to receive(:require).with("twilio-ruby").and_raise(LoadError, "cannot load such file -- twilio-ruby")

      expect(outcome(twilio_check)).to eq([false, { error_code: :misconfigured }])
    end

    it "does not call a stray ArgumentError from the probe a misconfiguration" do
      allow(messages).to receive(:list).and_raise(ArgumentError, "bug elsewhere")

      expect(outcome(twilio_check)).to eq([false, {}])
    end
  end

  describe "failure codes" do
    # Chains as twilio-ruby 7.13 raises them: see ErrorChains#chained and the probe in twilio_fake_server_spec.rb.
    # Twilio::HTTP::Client#send rescues Faraday::Error and re-raises it as a bare Twilio::REST::TwilioError.
    it_behaves_like "an error code hook",
                    -> { described_class.new("name", { account_sid: "ACtest", auth_token: "token" }) },
                    { Faraday::TimeoutError.new => :timeout, Faraday::ConnectionFailed.new("x") => :connection_error,
                      Faraday::SSLError.new("x") => :connection_error, URI::InvalidURIError.new => :misconfigured,
                      Timeout::Error.new => :timeout, Errno::ECONNREFUSED.new => :connection_error, LoadError.new => :misconfigured,
                      Twilio::REST::TwilioError.new => nil, ArgumentError.new => nil, RuntimeError.new => nil }

    context "with the error chains twilio-ruby actually raises" do
      let(:check) { twilio_check }

      {
        "refused" => [[Twilio::REST::TwilioError, Faraday::ConnectionFailed, Errno::ECONNREFUSED], :connection_error],
        "unresolvable host" => [[Twilio::REST::TwilioError, Faraday::ConnectionFailed, Socket::ResolutionError], :connection_error],
        "connection reset" => [[Twilio::REST::TwilioError, Faraday::ConnectionFailed, Errno::ECONNRESET], :connection_error],
        "not an HTTP server" => [[Twilio::REST::TwilioError, Faraday::ConnectionFailed, Net::HTTPBadResponse], :connection_error],
        "TLS failure" => [[Twilio::REST::TwilioError, Faraday::SSLError, OpenSSL::SSL::SSLError], :connection_error],
        "no answer" => [[Twilio::REST::TwilioError, Faraday::TimeoutError, Net::ReadTimeout], :timeout],
        "no answer to the connection" => [[Twilio::REST::TwilioError, Faraday::ConnectionFailed, Net::OpenTimeout], :timeout],
        "bare Faraday timeout" => [[Twilio::REST::TwilioError, Faraday::TimeoutError], :timeout],
        "account sid that is not a URL part" => [[URI::InvalidURIError], :misconfigured],
        "wrapper without a recognised cause" => [[Twilio::REST::TwilioError], nil]
      }.each do |label, (classes, code)|
        it "maps #{label} to #{code.inspect}" do
          expect(check.send(:error_code_for, chained(*classes))).to eq(code)
        end
      end
    end

    context "with the HTTP answers twilio-ruby raises as RestError" do
      let(:check) { twilio_check }

      {
        "wrong auth token (401, code 20003)" => [401, 20_003],
        "missing permission (403)" => [403, 20_403],
        "unknown resource (404)" => [404, 20_404],
        "server error (503)" => [503, 503]
      }.each do |label, (status, code)|
        it "withholds the code for #{label}" do
          expect(check.send(:error_code_for, twilio_rest_error(status, code))).to be_nil
        end
      end

      it "withholds a rejected login even when a network error wraps it" do
        error = chained(Twilio::REST::TwilioError, Faraday::ConnectionFailed, twilio_rest_error(401, 20_003))

        expect(check.send(:error_code_for, error)).to be_nil
      end

      it "withholds a proxy that refuses the connection, which Faraday reports as a connection failure" do
        error = chained(Twilio::REST::TwilioError, Faraday::ConnectionFailed, Net::HTTPClientException.new("407", nil))

        expect(check.send(:error_code_for, error)).to be_nil
      end

      it "withholds a rejected login even when a timeout wraps it" do
        error = chained(Faraday::TimeoutError, twilio_rest_error(403, 20_403))

        expect(check.send(:error_code_for, error)).to be_nil
      end
    end
  end
end
