# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"

describe Rack::Healthcheck::Checks::HTTPRequest do
  let(:expected_result) { "LIVE" }
  let(:config) do
    {
      url: "http://localhost.com",
      service_type: Rack::Healthcheck::Type::INTERNAL_SERVICE,
      expected_result: expected_result
    }
  end
  let(:http_request_check) { described_class.new("name", config) }

  it_behaves_like "an error code hook",
                  -> { described_class.new("name", config) },
                  { Net::ReadTimeout.new => :timeout, OpenSSL::SSL::SSLError.new => :connection_error,
                    Errno::EMFILE.new => :connection_error, SocketError.new => :connection_error,
                    LoadError.new => :misconfigured, Net::HTTPBadResponse.new => nil }

  describe ".new" do
    [nil, "localhost.com", "ftp://localhost.com", "x\nhttp://localhost.com"].each do |invalid_url|
      it "raises InvalidURL for #{invalid_url.inspect}" do
        expect { described_class.new("name", config.merge(url: invalid_url)) }
          .to raise_error(Rack::Healthcheck::Checks::HTTPRequest::InvalidURL)
      end
    end

    it "sets type as INTERNAL_SERVICE" do
      expect(http_request_check.type).to eq(Rack::Healthcheck::Type::INTERNAL_SERVICE)
    end
  end

  describe "#run" do
    subject(:run_it) { http_request_check.run }

    let(:response) { Net::HTTPOK.new("1.1", "200", "OK") }
    let(:body) { "LIVE" }

    before do
      allow(Net::HTTP).to receive(:start).and_return(response)
      allow(response).to receive(:body).and_return(body)
    end

    context "when server is available and returns the expected result" do
      it "sets status to true" do
        run_it

        expect(http_request_check.status).to be_truthy
      end
    end

    context "when the response differs from the expected result" do
      let(:body) { "something" }

      it "sets status to false" do
        run_it

        expect(http_request_check.status).to be_falsy
        expect(http_request_check.details).to include("Response body does not match")
      end
    end

    context "when the expected result is a regular expression" do
      let(:expected_result) { /\ALIVE \d+\z/ }

      it "accepts a matching response" do
        allow(response).to receive(:body).and_return("LIVE 42")
        run_it

        expect(http_request_check.status).to be(true)
      end

      it "rejects a non-matching response" do
        run_it

        expect(http_request_check.status).to be(false)
        expect(http_request_check.details).to include("Response body does not match")
      end
    end

    context "when server is down" do
      before do
        allow(Net::HTTP).to receive(:start).and_raise(Net::OpenTimeout, "unavailable")
      end

      it "sets status to false" do
        run_it

        expect(http_request_check.status).to be_falsy
        expect(http_request_check.details).to eq("unavailable")
      end
    end

    it "sets elapsed_time" do
      run_it

      expect(http_request_check.elapsed_time).to be_a(Numeric)
    end

    describe "upstream diagnostics" do
      def diagnostics
        http_request_check.public_diagnostics
      end

      {
        OpenSSL::SSL::SSLError => :connection_error, Errno::EMFILE => :connection_error, Errno::EHOSTUNREACH => :connection_error,
        Net::HTTPBadResponse => nil
      }.each do |error, code|
        it "reports #{error} as #{code.inspect} for an HTTP check" do
          allow(Net::HTTP).to receive(:start).and_raise(error, "private context")
          run_it

          expect(http_request_check.public_diagnostics).to eq(code ? { error_code: code } : {})
        end
      end

      it "keeps the status when a later failure is also recorded" do
        allow(response).to receive(:body).and_raise(IOError, "closed")
        run_it

        expect(http_request_check.public_diagnostics).to eq({ http_status: 200 })
      end

      it "classifies a refused loopback connection through the real socket" do
        allow(Net::HTTP).to receive(:start).and_call_original
        port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
        check = described_class.new("name", config.merge(url: "http://127.0.0.1:#{port}/"))
        check.run

        expect([check.status, check.public_diagnostics]).to eq([false, { error_code: :connection_error }])
      end

      it "offers nothing before the first run" do
        expect(http_request_check.public_diagnostics).to eq({})
      end

      it "records the status of a response that fails the body match" do
        allow(response).to receive(:body).and_return("something")
        run_it

        expect([http_request_check.status, diagnostics]).to eq([false, { http_status: 200 }])
      end

      it "records only the final status after a redirect" do
        redirect = Net::HTTPMovedPermanently.new("1.1", "301", "")
        redirect["location"] = "/ready"
        allow(Net::HTTP).to receive(:start).and_return(redirect, response)
        run_it

        expect([http_request_check.status, diagnostics]).to eq([true, { http_status: 200 }])
      end

      it "records no upstream status when redirects are exhausted" do
        redirect = Net::HTTPFound.new("1.1", "302", "")
        redirect["location"] = "/again"
        allow(Net::HTTP).to receive(:start).and_return(redirect)
        run_it

        expect([http_request_check.status, diagnostics]).to eq([false, {}])
      end

      it "records the final 503 after a redirect and fails" do
        redirect = Net::HTTPMovedPermanently.new("1.1", "301", "")
        redirect["location"] = "/ready"
        unavailable = Net::HTTPServiceUnavailable.new("1.1", "503", "")
        allow(Net::HTTP).to receive(:start).and_return(redirect, unavailable)
        run_it

        expect([http_request_check.status, diagnostics]).to eq([false, { http_status: 503 }])
      end

      it "records a timeout after a redirect without a status" do
        redirect = Net::HTTPMovedPermanently.new("1.1", "301", "")
        redirect["location"] = "/ready"
        calls = 0
        allow(Net::HTTP).to receive(:start) do
          calls += 1
          raise Net::ReadTimeout, "private context" if calls == 2

          redirect
        end
        run_it

        expect([http_request_check.status, diagnostics]).to eq([false, { error_code: :timeout }])
      end

      it "records no upstream status for a redirect without a location" do
        redirect = Net::HTTPFound.new("1.1", "302", "")
        allow(Net::HTTP).to receive(:start).and_return(redirect)
        run_it

        expect([http_request_check.status, diagnostics]).to eq([false, {}])
      end

      {
        Net::ReadTimeout => :timeout, Errno::ETIMEDOUT => :timeout, Net::OpenTimeout => :timeout,
        Net::WriteTimeout => :timeout, IO::TimeoutError => :timeout,
        Errno::ECONNREFUSED => :connection_error, Errno::ECONNRESET => :connection_error,
        SocketError => :connection_error, EOFError => :connection_error,
        OpenSSL::SSL::SSLError => :connection_error
      }.each do |error, code|
        it "classifies #{error} as #{code} without a status" do
          allow(Net::HTTP).to receive(:start).and_raise(error, "private context")
          run_it

          expect([http_request_check.status, diagnostics]).to eq([false, { error_code: code }])
        end
      end
    end
  end
end
