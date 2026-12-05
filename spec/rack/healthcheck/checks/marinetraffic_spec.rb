# frozen_string_literal: true

require "spec_helper"
require "socket"

describe Rack::Healthcheck::Checks::Marinetraffic do
  let(:config) { { api_name: "exportvessels", api_key: "test-only" } }
  let(:check) { described_class.new("name", config) }

  it_behaves_like "an error code hook",
                  -> { described_class.new("name", config) },
                  { Net::OpenTimeout.new => :timeout, Net::ReadTimeout.new => :timeout,
                    Net::WriteTimeout.new => :timeout,
                    Errno::ECONNREFUSED.new => :connection_error, Errno::ECONNRESET.new => :connection_error,
                    Errno::EMFILE.new => nil, Errno::EACCES.new => nil, Errno::EPERM.new => nil,
                    Errno::ETIMEDOUT.new => :timeout,
                    Errno::EHOSTUNREACH.new => :connection_error,
                    SocketError.new => :connection_error, EOFError.new => :connection_error,
                    OpenSSL::SSL::SSLError.new => :connection_error, LoadError.new => :misconfigured,
                    Net::HTTPClientException.new("401", nil) => nil, Net::HTTPFatalError.new("500", nil) => nil,
                    Net::HTTPBadResponse.new => nil, URI::InvalidURIError.new => nil, ArgumentError.new => nil }

  describe "#error_code_for with wrapped errors" do
    def code_for(*items)
      check.send(:error_code_for, chained(*items))
    end

    it "classifies a transport failure wrapped by a client library" do
      expect(code_for(RuntimeError, Errno::ECONNREFUSED)).to eq(:connection_error)
      expect(code_for(RuntimeError, Net::ReadTimeout)).to eq(:timeout)
    end

    it "classifies a wrapped TLS failure" do
      expect(code_for(RuntimeError, OpenSSL::SSL::SSLError)).to eq(:connection_error)
    end

    [Net::HTTPRetriableError, Net::HTTPClientException, Net::HTTPFatalError].each do |error_class|
      it "withholds #{error_class} even when a wrapper is classifiable" do
        expect(code_for(Errno::ECONNRESET, error_class.new("HTTP error", nil))).to be_nil
      end
    end

    [Errno::EACCES, Errno::EPERM, Net::HTTPBadResponse].each do |error_class|
      it "withholds #{error_class} even when a wrapper is classifiable" do
        expect(code_for(Errno::ECONNRESET, error_class)).to be_nil
      end
    end
  end

  # The host is hardcoded to https, so a real loopback socket is substituted for it: the target, TLS and timeouts
  # of Net::HTTP.start change, the check and Base#http_get run unmodified.
  describe "#run against a real loopback socket" do
    def redirect_to_loopback(port)
      allow(Net::HTTP).to receive(:start).and_wrap_original do |original, _host, _port, options, &block|
        original.call("127.0.0.1", port, nil, options.merge(use_ssl: false, open_timeout: 1, read_timeout: 0.3), &block)
      end
    end

    def use_loopback_proxy(port)
      allow(Net::HTTP).to receive(:start).and_wrap_original do |original, host, target_port, options, &block|
        original.call(host, target_port, "127.0.0.1", port, options.merge(open_timeout: 1, read_timeout: 1), &block)
      end
    end

    def with_responses(*responses, stall: false)
      server = TCPServer.new("127.0.0.1", 0)
      worker = Thread.new { responses.map { |response| serve_response(server.accept, response, stall) } }
      yield server.addr[1]
      raise "loopback server did not finish" unless worker.join(2)

      worker.value
    ensure
      worker&.kill&.join
      server&.close
    end

    def serve_response(client, response, stall)
      request = client.gets("\r\n\r\n")
      client.write(response) if response
      client.read if stall # Leave the response incomplete until Net::HTTP closes its end.
      request
    ensure
      client.close
    end

    def result
      check.run
      [check.status, check.public_diagnostics]
    end

    it "reports connection_error for a refused connection" do
      redirect_to_loopback(TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] })

      expect(result).to eq([false, { error_code: :connection_error }])
    end

    it "reports timeout for a server that never answers" do
      with_responses(nil, nil, stall: true) do |port|
        redirect_to_loopback(port)
        expect(result).to eq([false, { error_code: :timeout }])
      end
    end

    it "reports connection_error for a server that closes without answering" do
      # Net::HTTP retries an idempotent GET once after a dropped connection, so close every connection.
      with_responses(nil, nil) do |port|
        redirect_to_loopback(port)
        expect(result).to eq([false, { error_code: :connection_error }])
      end
    end

    [401, 403, 404, 429, 500].each do |status|
      it "publishes no code for an HTTP #{status}" do
        with_responses("HTTP/1.1 #{status} Test\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") do |port|
          redirect_to_loopback(port)
          expect(result).to eq([false, {}])
        end
      end
    end

    [302, 403, 407, 502].each do |status|
      it "publishes no code when a proxy rejects HTTPS CONNECT with HTTP #{status}" do
        requests = with_responses("HTTP/1.1 #{status} Test\r\nContent-Length: 0\r\n\r\n") do |port|
          use_loopback_proxy(port)
          expect(result).to eq([false, {}])
        end
        expect(requests.first).to start_with("CONNECT services.marinetraffic.com:443 HTTP/1.1\r\n")
      end
    end

    it "publishes no code for a malformed HTTP response" do
      with_responses("not HTTP\r\n") do |port|
        redirect_to_loopback(port)
        expect(result).to eq([false, {}])
      end
    end

    it "keeps following redirects and passes on an HTTP 200 from the new path" do
      redirect = "HTTP/1.1 302 Found\r\nLocation: /new-path\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
      success = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
      requests = with_responses(redirect, success) do |port|
        redirect_to_loopback(port)
        expect(result).to eq([true, {}])
      end
      expect(requests.last).to start_with("GET /new-path HTTP/1.1\r\n")
    end

    it "passes on a 200 response" do
      requests = with_responses("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") do |port|
        redirect_to_loopback(port)
        expect(result).to eq([true, {}])
      end
      expect(requests.first).to start_with("GET /api/exportvessels/test-only/protocol:jsono HTTP/1.1\r\n")
    end
  end
end
