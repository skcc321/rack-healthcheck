# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "pusher"
require "httpclient"
require "socket"

describe Rack::Healthcheck::Checks::Pusher do
  let(:config) { { app_id: "1", key: "key-public", secret: "secret-value", cluster: "eu" } }
  let(:check) { described_class.new("name", config) }

  def result_of(probe)
    probe.run
    [probe.status, probe.public_diagnostics]
  end

  # A real HTTP server on a loopback port that answers every request with the given status and body.
  def with_http_server(status, body = "{}")
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      loop do
        client = server.accept
        begin
          while (line = client.gets) && line != "\r\n"; end
          client.write("HTTP/1.1 #{status} Status\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        ensure
          client.close
        end
      end
    rescue IOError, SystemCallError
      nil
    end
    yield server.addr[1]
  ensure
    server&.close
    thread.join(1) || thread.kill if thread
  end

  # The check only knows a cluster, so point the real client it builds at a loopback port without TLS.
  def point_client_at(port, tls: false, timeout: 1)
    allow(Pusher::Client).to receive(:new).and_wrap_original do |original, **options|
      original.call(**options, host: "127.0.0.1", port: port, use_tls: tls).tap { |client| client.timeout = timeout }
    end
  end

  def raised_by_client(port, **client_options)
    point_client_at(port, **client_options)
    Pusher::Client.new(app_id: "1", key: "k", secret: "s").get("/channels")
    raise "the server did not fail"
  rescue StandardError => e
    e
  end

  describe ".new" do
    it "sets type as EXTERNAL_SERVICE" do
      expect(check.type).to eq(Rack::Healthcheck::Type::EXTERNAL_SERVICE)
    end
  end

  describe "failure codes" do
    it_behaves_like "an error code hook",
                    -> { described_class.new("name", config) },
                    { HTTPClient::ConnectTimeoutError.new => :timeout, HTTPClient::SendTimeoutError.new => :timeout,
                      HTTPClient::ReceiveTimeoutError.new => :timeout, Timeout::Error.new => :timeout,
                      Errno::ECONNREFUSED.new => :connection_error, Errno::ECONNRESET.new => :connection_error,
                      SocketError.new => :connection_error, OpenSSL::SSL::SSLError.new => :connection_error,
                      HTTPClient::KeepAliveDisconnected.new => :connection_error,
                      Pusher::ConfigurationError.new(:key) => :misconfigured, URI::InvalidComponentError.new => :misconfigured,
                      LoadError.new => :misconfigured,
                      Pusher::AuthenticationError.new => nil, Pusher::Error.new => nil, Pusher::HTTPError.new => nil,
                      HTTPClient::BadResponseError.new("bad") => nil, ArgumentError.new => nil, RuntimeError.new => nil }

    context "with the network error chains pusher 2.1 actually raises" do
      {
        "connect timeout" => [[Pusher::HTTPError, HTTPClient::ConnectTimeoutError], :timeout],
        "send timeout" => [[Pusher::HTTPError, HTTPClient::SendTimeoutError], :timeout],
        "receive timeout" => [[Pusher::HTTPError, HTTPClient::ReceiveTimeoutError], :timeout],
        "refused" => [[Pusher::HTTPError, Errno::ECONNREFUSED], :connection_error],
        "unresolvable host" => [[Pusher::HTTPError, Socket::ResolutionError], :connection_error],
        "dropped keep-alive connection" => [[HTTPClient::KeepAliveDisconnected], :connection_error],
        "TLS failure" => [[OpenSSL::SSL::SSLError], :connection_error],
        "missing credential" => [[Pusher::ConfigurationError], :misconfigured]
      }.each do |label, (classes, code)|
        it "maps #{label} to #{code.inspect}" do
          expect(check.send(:error_code_for, chained(*classes))).to eq(code)
        end
      end

      it "keeps the original error on the wrapper the way the gem does" do
        error = pusher_http_error(HTTPClient::ReceiveTimeoutError)

        expect(error.original_error).to equal(error.cause)
        expect(check.send(:error_code_for, error)).to eq(:timeout)
      end
    end

    context "with the configuration, authentication and unknown error chains pusher 2.1 actually raises" do
      {
        "malformed cluster" => [[URI::InvalidComponentError], :misconfigured],
        "rejected key or signature (401)" => [[Pusher::AuthenticationError], nil],
        "rejected key wrapped in a connection error" => [[Errno::ECONNREFUSED, Pusher::AuthenticationError], nil],
        "rejected key under a timeout" => [[HTTPClient::ReceiveTimeoutError, Pusher::AuthenticationError], nil],
        "HTTP error without a body of its own (400, 403, 404, 5xx)" => [[Pusher::Error], nil],
        "unknown error wrapped by the client" => [[Pusher::HTTPError, HTTPClient::BadResponseError], nil],
        "unknown error" => [[RuntimeError], nil]
      }.each do |label, (classes, code)|
        it "maps #{label} to #{code.inspect}" do
          expect(check.send(:error_code_for, chained(*classes))).to eq(code)
        end
      end
    end

    context "with a real client against refused and unresolvable local targets" do
      let(:closed_port) { TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] } }

      it "reports a refused connection as connection_error" do
        raised = raised_by_client(closed_port)

        expect(chain_of(raised)).to include(Pusher::HTTPError, Errno::ECONNREFUSED)
        point_client_at(closed_port)
        expect(result_of(check)).to eq([false, { error_code: :connection_error }])
      end

      it "reports an unresolvable host as connection_error" do
        allow(Pusher::Client).to receive(:new).and_wrap_original do |original, **options|
          original.call(**options, host: "no-such-host.invalid", use_tls: false)
        end

        expect(result_of(check)).to eq([false, { error_code: :connection_error }])
      end
    end

    context "with a real client against silent local sockets" do
      it "reports a server that never answers as timeout" do
        TCPServer.open("127.0.0.1", 0) do |silent|
          expect(chain_of(raised_by_client(silent.addr[1], timeout: 0.3))).to include(HTTPClient::ReceiveTimeoutError)
          point_client_at(silent.addr[1], timeout: 0.3)

          expect(result_of(check)).to eq([false, { error_code: :timeout }])
        end
      end

      it "reports a connect that never completes as timeout", if: RUBY_PLATFORM.include?("linux") do
        # A listener with backlog 1 and the backlog filled: the next connect stays pending.
        server = Socket.new(:INET, :STREAM)
        server.bind(Addrinfo.tcp("127.0.0.1", 0))
        server.listen(1)
        fillers = Array.new(3) do
          Socket.new(:INET, :STREAM).tap { |s| s.connect_nonblock(server.local_address, exception: false) }
        end
        point_client_at(server.local_address.ip_port, timeout: 0.3)

        expect(result_of(check)).to eq([false, { error_code: :timeout }])
      ensure
        [server, *fillers].compact.each(&:close)
      end
    end

    context "with a real client against sockets that drop or mis-answer" do
      it "reports a server that closes the connection without answering as connection_error" do
        TCPServer.open("127.0.0.1", 0) do |server|
          thread = Thread.new { loop { server.accept.tap(&:gets).close } }
          point_client_at(server.addr[1])

          expect(result_of(check)).to eq([false, { error_code: :connection_error }])
          thread.kill
        end
      end

      it "reports TLS against a plain-HTTP port as connection_error" do
        TCPServer.open("127.0.0.1", 0) do |server|
          # Answers the client's TLS hello with plain HTTP, as a non-TLS port does.
          thread = Thread.new { loop { server.accept.tap { |c| c.readpartial(4096) }.tap { |c| c.write("HTTP/1.1 400 Bad Request\r\n\r\n") }.close } }
          expect(raised_by_client(server.addr[1], tls: true)).to be_a(OpenSSL::SSL::SSLError)
          point_client_at(server.addr[1], tls: true)

          expect(result_of(check)).to eq([false, { error_code: :connection_error }])
          thread.kill
        end
      end
    end

    context "with a real HTTP server on a local port" do
      it "reports a successful answer as healthy" do
        with_http_server(200, '{"channels": {}}') do |port|
          point_client_at(port)

          expect(result_of(check)).to eq([true, {}])
        end
      end

      { 400 => Pusher::Error, 401 => Pusher::AuthenticationError, 403 => Pusher::Error, 404 => Pusher::Error,
        500 => Pusher::Error }.each do |status, error_class|
        it "reports HTTP #{status} (#{error_class}) without a code" do
          with_http_server(status, "denied") do |port|
            expect(raised_by_client(port).class).to eq(error_class)
            point_client_at(port)

            expect(result_of(check)).to eq([false, {}])
          end
        end
      end

      it "does not publish the server's message or the secret" do
        with_http_server(401, "Invalid secret-value") do |port|
          point_client_at(port)
          check.run

          expect(check.public_diagnostics.to_s).not_to include("secret-value")
        end
      end
    end

    context "with a configuration the client rejects" do
      { "app_id" => { app_id: nil }, "key" => { key: nil }, "secret" => { secret: nil } }.each do |name, override|
        it "reports a missing #{name} as misconfigured" do
          expect(result_of(described_class.new("name", config.merge(override)))).to eq([false, { error_code: :misconfigured }])
        end
      end

      it "reports a malformed cluster as misconfigured" do
        expect(result_of(described_class.new("name", config.merge(cluster: "bad host!")))).to eq([false, { error_code: :misconfigured }])
      end
    end

    it "loads httpclient itself, because pusher only does so when it sends a request and the hook needs its classes" do
      http_client = HTTPClient
      hide_const("HTTPClient")
      probe = described_class.new("name", config.merge(key: nil))
      allow(probe).to receive(:require).and_call_original
      allow(probe).to receive(:require).with("httpclient") { stub_const("HTTPClient", http_client) && true }

      expect(result_of(probe)).to eq([false, { error_code: :misconfigured }])
    end

    it "reports a missing pusher gem as misconfigured, even though the hook cannot resolve the client constants" do
      hide_const("Pusher")
      probe = described_class.new("name", config)
      allow(probe).to receive(:require).with("pusher").and_raise(LoadError, "cannot load such file -- pusher")

      expect(result_of(probe)).to eq([false, { error_code: :misconfigured }])
    end
  end
end
