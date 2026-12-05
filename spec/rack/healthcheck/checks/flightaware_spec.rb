# frozen_string_literal: true

require "spec_helper"
require "socket"
require "base64"
require "rack/mock"
require "FlightXML2RESTDriver"

RSpec.describe Rack::Healthcheck::Checks::Flightaware do
  let(:config) { { user: "fixture-user", api_key: "fixture-key" } }
  let(:check) { described_class.new("flightaware", config) }

  it_behaves_like "an error code hook",
                  -> { described_class.new("flightaware", config) },
                  { RestClient::Exceptions::OpenTimeout.new => :timeout,
                    RestClient::Exceptions::ReadTimeout.new => :timeout,
                    OpenSSL::SSL::SSLError.new => :connection_error,
                    RestClient::ServerBrokeConnection.new => :connection_error,
                    Errno::ECONNREFUSED.new => :connection_error,
                    SocketError.new => :connection_error,
                    LoadError.new => :misconfigured,
                    RestClient::RequestTimeout.new => nil,
                    RestClient::Exception.new => nil }

  it "reports misconfigured without auto-loading the legacy SDK" do
    expect(FlightXML2REST).not_to receive(:new)
    hide_const("FlightXML2REST")
    hide_const("RestClient")
    expect(check).not_to receive(:require).with("FlightXML2RESTDriver")
    expect(outcome).to eq([false, { error_code: :misconfigured }])
  end

  [RestClient::Unauthorized, RestClient::Forbidden, Net::HTTPRetriableError, Net::HTTPClientException,
   Net::HTTPFatalError].each do |status_error|
    it "withholds #{status_error} even under a connection wrapper" do
      error = chained(RestClient::ServerBrokeConnection, status_error.new("fixture response", nil))
      expect(check.send(:error_code_for, error)).to be_nil
    end
  end

  it "classifies a certificate verification error by its SSL cause" do
    error = chained(RestClient::SSLCertificateNotVerified, OpenSSL::SSL::SSLError)
    expect(check.send(:error_code_for, error)).to eq(:connection_error)
  end

  def outcome
    check.run
    [check.status, check.public_diagnostics]
  end

  # The driver stores its client in a process-wide global. Keep the real SDK and HTTP transport, redirect the
  # constructed resource to loopback, and restore the original state after each example.
  describe "with a loopback HTTP peer" do
    around do |example|
      saved = $api # rubocop:disable Style/GlobalVars
      example.run
    ensure
      $api = saved # rubocop:disable Style/GlobalVars
    end

    def endpoint(url, proxy: nil, read_timeout: 2)
      allow(FlightXML2REST).to receive(:new).and_wrap_original do |original, user, key|
        original.call(user, key, url).tap do
          $api.options.merge!(proxy: proxy, open_timeout: 2, read_timeout: read_timeout) # rubocop:disable Style/GlobalVars
        end
      end
    end

    def response(status, body = "")
      "HTTP/1.1 #{status} Fixture\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
    end

    def with_peer(reply, protocol: :http)
      TCPServer.open("127.0.0.1", 0) do |server|
        requests = Queue.new
        peer = Thread.new do
          socket = server.accept
          request = protocol == :http ? read_request(socket) : socket.readpartial(4096)
          requests << request
          socket.write(reply) if reply
        ensure
          socket&.close
        end
        yield "http://127.0.0.1:#{server.addr[1]}/", requests
        peer.value
      ensure
        peer&.kill&.join
      end
    end

    def read_request(socket)
      request = +""
      while (line = socket.gets)
        request << line
        break if line == "\r\n"
      end
      length = request[/^Content-Length: (\d+)/i, 1]
      request << socket.read(Integer(length)) if length
      request
    end

    def expect_chain(*classes)
      expect(check).to receive(:error_code_for).and_wrap_original do |classify, error|
        expect(chain_of(error)).to eq(classes)
        classify.call(error)
      end
    end

    it "keeps the existing authenticated PRG AirportInfo probe" do
      with_peer(response(200, '{"AirportInfoResult":{}}')) do |url, requests|
        endpoint(url)
        expect(outcome).to eq([true, {}])
        request = requests.pop(true)
        expect(request).to start_with("POST /AirportInfo HTTP/")
        expect(request).to include("Authorization: Basic #{Base64.strict_encode64('fixture-user:fixture-key')}",
                                   "airportCode=PRG")
      end
    end

    {
      302 => RestClient::Found, 401 => RestClient::Unauthorized, 403 => RestClient::Forbidden,
      404 => RestClient::NotFound, 408 => RestClient::RequestTimeout, 429 => RestClient::TooManyRequests,
      500 => RestClient::InternalServerError, 503 => RestClient::ServiceUnavailable
    }.each do |status, error_class|
      it "leaves HTTP #{status} without a public code" do
        with_peer(response(status, "fixture-private-response")) do |url, _requests|
          endpoint(url)
          expect_chain(error_class)
          expect(outcome).to eq([false, {}])
        end
      end
    end

    { 302 => Net::HTTPRetriableError, 403 => Net::HTTPClientException, 407 => Net::HTTPClientException,
      503 => Net::HTTPFatalError }.each do |status, error_class|
      it "leaves CONNECT #{status} without a public code" do
        with_peer(response(status)) do |proxy, requests|
          endpoint("https://flightaware.invalid/", proxy: proxy)
          expect_chain(error_class)
          expect(outcome).to eq([false, {}])
          expect(requests.pop(true)).to start_with("CONNECT flightaware.invalid:443 HTTP/")
        end
      end
    end

    it "does not expose a rejected API key or upstream response in the detailed endpoint" do
      with_peer(response(401, "fixture-private-response")) do |url, _requests|
        endpoint(url)
        configuration = Rack::Healthcheck::Configuration.new
        configuration.checks = [check]
        configuration.basic_auth = { credentials: "monitor:fixture-monitor" }
        allow(Rack::Healthcheck).to receive(:configuration).and_return(configuration)
        app = Rack::Healthcheck::Middleware.new(->(_env) { [404, {}, []] })
        auth = Base64.strict_encode64("monitor:fixture-monitor")

        report = Rack::MockRequest.new(app).get("/healthcheck/complete", "HTTP_AUTHORIZATION" => "Basic #{auth}")

        expect(report.status).to eq(503)
        result = JSON.parse(report.body).fetch("checks").first
        expect(result).to include("status" => false)
        expect(result.keys).not_to include("error_code", "http_status", "details", "url")
        expect(report.body).not_to include("fixture-key", "fixture-private-response")
      end
    end

    it "leaves a peer that does not speak HTTP without a code" do
      with_peer("not http\r\n\r\n") do |url, _requests|
        endpoint(url)
        expect(outcome).to eq([false, {}])
      end
    end

    it "reports a dropped connection" do
      with_peer(nil) do |url, _requests|
        endpoint(url)
        expect_chain(RestClient::ServerBrokeConnection, EOFError)
        expect(outcome).to eq([false, { error_code: :connection_error }])
      end
    end

    it "reports a TLS handshake failure" do
      with_peer(response(200), protocol: :tls) do |url, _requests|
        endpoint(url.sub("http:", "https:"))
        expect_chain(OpenSSL::SSL::SSLError)
        expect(outcome).to eq([false, { error_code: :connection_error }])
      end
    end

    it "reports an actual read timeout" do
      TCPServer.open("127.0.0.1", 0) do |server|
        endpoint("http://127.0.0.1:#{server.addr[1]}/", read_timeout: 0.15)
        expect_chain(RestClient::Exceptions::ReadTimeout, Net::ReadTimeout)
        expect(outcome).to eq([false, { error_code: :timeout }])
      end
    end

    it "leaves a malformed proxy URI unclassified rather than guessing about global proxy configuration" do
      endpoint("https://flightaware.invalid/", proxy: "http://[invalid/")
      expect_chain(URI::InvalidURIError)
      expect(outcome).to eq([false, {}])
    end

    it "reports a refused connection" do
      port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
      endpoint("http://127.0.0.1:#{port}/")
      expect_chain(Errno::ECONNREFUSED, Errno::ECONNREFUSED)
      expect(outcome).to eq([false, { error_code: :connection_error }])
    end
  end
end
