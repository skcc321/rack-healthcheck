# frozen_string_literal: true

require_relative "../support/error_code_hook_examples"
require_relative "../support/error_chains"
require "rack/healthcheck"
require "mailgunner"
require "socket"

describe Rack::Healthcheck::Checks::Mailgunner do
  let(:config) { { domain: "mg.example.test", api_key: "key-secret" } }
  let(:check) { described_class.new("name", config) }

  def result_of(probe)
    probe.run
    [probe.status, probe.public_diagnostics]
  end

  # A real HTTP server on a loopback port that answers every request with the given status and JSON body.
  def with_http_server(status, body = "{}")
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      loop do
        client = server.accept
        begin
          while (line = client.gets) && line != "\r\n"; end
          client.write("HTTP/1.1 #{status} Status\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" \
                       "Connection: close\r\n\r\n#{body}")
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
    thread&.join
  end

  # The gem always talks TLS to port 443 of config.api_host, so point its Net::HTTP at a loopback port without TLS.
  def point_client_at(port, read_timeout: 1)
    allow(Net::HTTP).to receive(:new).and_wrap_original do |original, *|
      original.call("127.0.0.1", port).tap do |http|
        http.read_timeout = read_timeout
        http.open_timeout = read_timeout
        allow(http).to receive(:use_ssl=)
      end
    end
  end

  def raised_by_client(port)
    point_client_at(port)
    Mailgunner::Client.new(domain: "d", api_key: "k").get_domains
    raise "the server did not fail"
  rescue Mailgunner::Error, SystemCallError, Timeout::Error => e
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
                    { Net::OpenTimeout.new => :timeout, Net::ReadTimeout.new => :timeout,
                      Errno::ECONNREFUSED.new => :connection_error, Errno::ECONNRESET.new => :connection_error,
                      SocketError.new => :connection_error, EOFError.new => :connection_error,
                      OpenSSL::SSL::SSLError.new => :connection_error,
                      LoadError.new => :misconfigured,
                      Mailgunner::AuthenticationError.new => nil, Mailgunner::ClientError.new => nil,
                      Mailgunner::ServerError.new => nil, Mailgunner::Error.new => nil,
                      KeyError.new => nil, ArgumentError.new => nil, RuntimeError.new => nil }

    context "with the error chains the client and Net::HTTP actually raise" do
      {
        "connect timeout" => [[Net::OpenTimeout], :timeout],
        "read timeout" => [[Net::ReadTimeout], :timeout],
        "refused" => [[Errno::ECONNREFUSED], :connection_error],
        "unresolvable host" => [[Socket::ResolutionError], :connection_error],
        "dropped connection" => [[Errno::ECONNRESET], :connection_error],
        "TLS failure" => [[OpenSSL::SSL::SSLError], :connection_error],
        "wrong API key (401)" => [[Mailgunner::AuthenticationError], nil],
        "forbidden (403)" => [[Mailgunner::ClientError], nil],
        "server error (500)" => [[Mailgunner::ServerError], nil],
        "wrong API key wrapped in a connection error" => [[Errno::ECONNREFUSED, Mailgunner::AuthenticationError], nil],
        "wrong API key under a timeout" => [[Net::ReadTimeout, Mailgunner::AuthenticationError], nil],
        "forbidden under a timeout" => [[Net::ReadTimeout, Mailgunner::ClientError], nil],
        "proxy denial under a timeout" => [[Net::ReadTimeout, Net::HTTPClientException.new("denied", nil)], nil]
      }.each do |label, (classes, code)|
        it "maps #{label} to #{code.inspect}" do
          expect(check.send(:error_code_for, chained(*classes))).to eq(code)
        end
      end
    end

    context "with a real client against failing local sockets" do
      let(:closed_port) { TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] } }

      it "reports a refused connection as connection_error" do
        raised = raised_by_client(closed_port)

        expect(raised).to be_a(Errno::ECONNREFUSED)
        expect(result_of(check)).to eq([false, { error_code: :connection_error }])
      end

      it "reports a server that never answers as timeout" do
        TCPServer.open("127.0.0.1", 0) do |silent|
          point_client_at(silent.addr[1], read_timeout: 0.3)

          expect(result_of(check)).to eq([false, { error_code: :timeout }])
        end
      end

      it "reports a server that closes the connection without answering as connection_error" do
        TCPServer.open("127.0.0.1", 0) do |server|
          # Net::HTTP retries an idempotent request once, so every connection is accepted and dropped.
          thread = Thread.new { loop { server.accept.tap(&:gets).close } }
          begin
            point_client_at(server.addr[1])

            expect(result_of(check)).to eq([false, { error_code: :connection_error }])
          ensure
            thread.kill
          end
        end
      end
    end

    context "with a real HTTP server on a local port" do
      it "reports a successful answer as healthy" do
        with_http_server(200, '{"items": []}') do |port|
          point_client_at(port)

          expect(result_of(check)).to eq([true, {}])
        end
      end

      { 302 => Mailgunner::Error, 401 => Mailgunner::AuthenticationError, 403 => Mailgunner::ClientError,
        404 => Mailgunner::ClientError, 429 => Mailgunner::ClientError, 500 => Mailgunner::ServerError }.each do |status, error_class|
        it "reports HTTP #{status} (#{error_class}) without a code" do
          with_http_server(status, '{"message": "Forbidden"}') do |port|
            expect(raised_by_client(port).class).to eq(error_class)
            expect(result_of(check)).to eq([false, {}])
          end
        end
      end

      it "does not publish the server's message or the API key" do
        with_http_server(401, '{"message": "Invalid key-secret"}') do |port|
          point_client_at(port)
          check.run

          expect(check.public_diagnostics.to_s).not_to include("key-secret")
        end
      end
    end

    context "with a real loopback CONNECT proxy" do
      [302, 403, 407, 502].each do |status|
        it "withholds HTTP #{status} from the proxy" do
          with_http_server(status) do |port|
            allow(Net::HTTP).to receive(:new).and_wrap_original do |original, host, destination_port|
              original.call(host, destination_port, "127.0.0.1", port).tap do |http|
                http.open_timeout = http.read_timeout = 1
              end
            end

            expect { Mailgunner::Client.new(**config).get_domains }.to raise_error(Net::HTTPExceptions)
            expect(result_of(check)).to eq([false, {}])
          end
        end
      end
    end

    context "when no API key is configured" do
      around do |example|
        saved = ENV.delete("MAILGUN_API_KEY")
        example.run
      ensure
        ENV["MAILGUN_API_KEY"] = saved if saved
      end

      before { allow(Mailgunner).to receive(:config).and_return(Mailgunner::Config.new) }

      it "reports the missing key as misconfigured" do
        expect(result_of(described_class.new("name", { domain: "mg.example.test" }))).to eq([false, { error_code: :misconfigured }])
      end

      it "does not publish the missing-key message" do
        probe = described_class.new("name", { domain: "mg.example.test" })
        probe.run

        expect(probe.details).to include("MAILGUN_API_KEY")
        expect(probe.public_diagnostics).to eq({ error_code: :misconfigured })
      end
    end

    it "does not call an unrelated constructor KeyError a misconfiguration" do
      allow(Mailgunner::Client).to receive(:new).and_raise(KeyError.new("unrelated", key: :unrelated, receiver: {}))

      expect(result_of(check)).to eq([false, {}])
    end

    it "keeps the original failure for a KeyError that carries no key" do
      allow(Mailgunner::Client).to receive(:new).and_raise(KeyError, "built without a key")
      probe = described_class.new("name", config)
      probe.run

      expect([probe.status, probe.details, probe.public_diagnostics]).to eq([false, "built without a key", {}])
    end

    it "does not call a stray KeyError from the request a misconfiguration" do
      client = instance_double(Mailgunner::Client)
      allow(Mailgunner::Client).to receive(:new).and_return(client)
      allow(client).to receive(:get_domains).and_raise(KeyError, "bug elsewhere")

      expect(result_of(check)).to eq([false, {}])
    end

    it "reports a missing mailgunner gem as misconfigured, even though the hook cannot resolve the client constants" do
      hide_const("Mailgunner")
      probe = described_class.new("name", config)
      allow(probe).to receive(:require).with("mailgunner").and_raise(LoadError, "cannot load such file -- mailgunner")

      expect(result_of(probe)).to eq([false, { error_code: :misconfigured }])
    end
  end
end
