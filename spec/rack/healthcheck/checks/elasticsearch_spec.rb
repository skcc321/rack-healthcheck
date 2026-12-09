# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "elasticsearch"
require "socket"

describe Rack::Healthcheck::Checks::Elasticsearch do
  let(:config) { { url: "http://127.0.0.1:9200" } }
  let(:es_check) { described_class.new("name", config) }
  let(:cluster) { double(health: true) }
  let(:client) { double(cluster: cluster) }

  describe ".new" do
    it "sets type as DATABASE" do
      expect(es_check.type).to eq(Rack::Healthcheck::Type::DATABASE)
    end
  end

  describe "#run" do
    subject(:run_it) { es_check.run }

    before do
      allow(Elasticsearch::Client).to receive(:new).and_return(client)
    end

    context "when elasticsearch is available" do
      it "sets status to true" do
        run_it

        expect(es_check.status).to be_truthy
      end

      it "passes the url and the timeout to the client" do
        run_it

        expect(Elasticsearch::Client).to have_received(:new)
          .with(url: "http://127.0.0.1:9200", log: true, request_timeout: described_class::TIMEOUT)
      end
    end

    context "when elasticsearch is down" do
      before do
        allow(cluster).to receive(:health).and_raise(StandardError)
      end

      it "sets status to false" do
        run_it

        expect(es_check.status).to be_falsy
      end
    end

    it "sets elapsed_time" do
      run_it

      expect(es_check.elapsed_time).to_not be_nil
    end
  end

  describe "failure codes" do
    def result_for(config)
      check = described_class.new("name", config)
      check.run
      [check.status, check.public_diagnostics]
    end

    it_behaves_like "an error code hook",
                    -> { described_class.new("name", {}) },
                    { Faraday::TimeoutError.new => :timeout, Net::ReadTimeout.new => :timeout,
                      Faraday::ConnectionFailed.new("x") => :connection_error, Faraday::SSLError.new("x") => :connection_error,
                      OpenSSL::SSL::SSLError.new => :connection_error, Errno::ECONNREFUSED.new => :connection_error,
                      described_class.const_get(:ConfigurationError, false).new => :misconfigured, LoadError.new => :misconfigured,
                      Elastic::Transport::Transport::Errors::Unauthorized.new => nil,
                      Elastic::Transport::Transport::Errors::Forbidden.new => nil,
                      Elastic::Transport::Transport::Errors::ServiceUnavailable.new => nil,
                      Elastic::Transport::Transport::Errors::NotFound.new => nil,
                      Elastic::Transport::Transport::Error.new => nil, ArgumentError.new => nil,
                      URI::InvalidURIError.new => nil, RuntimeError.new => nil }

    context "with the error chains the elasticsearch client actually raises" do
      let(:check) { described_class.new("name", {}) }

      {
        "refused" => [[Elastic::Transport::Transport::Error, Faraday::ConnectionFailed, Errno::ECONNREFUSED], :connection_error],
        "unresolvable host" => [[Elastic::Transport::Transport::Error, Faraday::ConnectionFailed, Socket::ResolutionError], :connection_error],
        "no answer" => [[Elastic::Transport::Transport::Error, Faraday::TimeoutError, Net::ReadTimeout], :timeout],
        "no TLS answer" => [[Elastic::Transport::Transport::Error, Faraday::ConnectionFailed, Net::OpenTimeout], :timeout],
        "not HTTP" => [[Elastic::Transport::Transport::Error, Faraday::ConnectionFailed, Net::HTTPBadResponse], :connection_error],
        "TLS to a plain server" => [[Elastic::Transport::Transport::Error, Faraday::SSLError, OpenSSL::SSL::SSLError], :connection_error],
        "wrong login" => [[Elastic::Transport::Transport::Errors::Unauthorized], nil],
        "missing permission" => [[Elastic::Transport::Transport::Errors::Forbidden], nil],
        "server unavailable" => [[Elastic::Transport::Transport::Errors::ServiceUnavailable], nil],
        "not Elasticsearch" => [[Elasticsearch::UnsupportedProductError], nil]
      }.each do |label, (classes, code)|
        it "maps #{label} to #{code.inspect}" do
          expect(check.send(:error_code_for, chained(*classes))).to eq(code)
        end
      end
    end

    context "with withheld failures wrapped by a connection error" do
      let(:check) { described_class.new("name", {}) }

      {
        "login rejected behind a connection failure" => [[Elastic::Transport::Transport::Error, Faraday::ConnectionFailed,
                                                          Elastic::Transport::Transport::Errors::Unauthorized], nil],
        "permission denied behind a connection failure" => [[Elastic::Transport::Transport::Error,
                                                             Faraday::ConnectionFailed,
                                                             Elastic::Transport::Transport::Errors::Forbidden], nil],
        "login rejected as the outer error of a connection failure" => [[Elastic::Transport::Transport::Errors::Unauthorized,
                                                                         Faraday::ConnectionFailed], nil],
        "login rejected as the cause of a timeout" => [[Faraday::TimeoutError,
                                                        Elastic::Transport::Transport::Errors::Unauthorized], nil],
        "server unavailable behind a connection failure" => [[Elastic::Transport::Transport::Errors::ServiceUnavailable,
                                                              Faraday::ConnectionFailed], nil],
        "not Elasticsearch behind a connection failure" => [[Elasticsearch::UnsupportedProductError,
                                                             Faraday::ConnectionFailed], nil]
      }.each do |label, (classes, code)|
        it "maps #{label} to #{code.inspect}" do
          expect(check.send(:error_code_for, chained(*classes))).to eq(code)
        end
      end
    end

    context "with HTTP answers from a CONNECT proxy" do
      {
        "403 Forbidden" => Net::HTTPClientException,
        "301 Moved Permanently" => Net::HTTPRetriableError,
        "502 Bad Gateway" => Net::HTTPFatalError
      }.each do |response, error_class|
        it "withholds the code after the proxy answers #{response}" do
          error = chained(Elastic::Transport::Transport::Error, Faraday::ConnectionFailed, error_class.new(response, nil))
          expect(es_check.send(:error_code_for, error)).to be_nil
        end
      end
    end

    context "with the error chains nested deeper than the client makes them" do
      let(:check) { described_class.new("name", {}) }

      {
        "refused behind an extra application wrapper" => [[RuntimeError, Elastic::Transport::Transport::Error,
                                                           Faraday::ConnectionFailed, Errno::ECONNREFUSED], :connection_error],
        "timeout behind an extra application wrapper" => [[RuntimeError, Elastic::Transport::Transport::Error,
                                                           Faraday::TimeoutError, Net::ReadTimeout], :timeout],
        "unrecognised cause behind the transport" => [[Elastic::Transport::Transport::Error, RuntimeError], nil],
        "unrecognised cause behind a connection failure" => [[Elastic::Transport::Transport::Error,
                                                              Faraday::ConnectionFailed, RuntimeError], :connection_error]
      }.each do |label, (classes, code)|
        it "maps #{label} to #{code.inspect}" do
          expect(check.send(:error_code_for, chained(*classes))).to eq(code)
        end
      end
    end

    # A one-shot local server that answers the first request with the given status, as Elasticsearch would (unless
    # product is false, which leaves out the header that marks the server as Elasticsearch).
    def answering(status, product: true)
      header = product ? "x-elastic-product: Elasticsearch\r\n" : ""
      TCPServer.open("127.0.0.1", 0) do |server|
        requested = false
        thread = Thread.new do
          socket = server.accept
          socket.readpartial(4096)
          requested = true
          socket.write "HTTP/1.1 #{status} X\r\n#{header}content-type: application/json\r\n" \
                       "content-length: 2\r\nconnection: close\r\n\r\n{}"
          socket.close
        rescue IOError
          nil
        end
        begin
          yield "http://127.0.0.1:#{server.addr[1]}"
        ensure
          server.close
          thread.join(2)
        end
        expect(requested).to be(true)
      end
    end

    context "with a real client against local sockets" do
      let(:closed_port) { TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] } }

      it "reports a refused connection as connection_error" do
        expect(result_for(url: "http://127.0.0.1:#{closed_port}")).to eq([false, { error_code: :connection_error }])
      end

      it "reports a server that never answers as timeout" do
        stub_const("Rack::Healthcheck::Checks::Base::TIMEOUT", 0.3)
        TCPServer.open("127.0.0.1", 0) do |silent|
          expect(result_for(url: "http://127.0.0.1:#{silent.addr[1]}")).to eq([false, { error_code: :timeout }])
        end
      end

      ["not a url", "http://:abc"].each do |url|
        it "reports the unusable url #{url.inspect} as misconfigured" do
          expect(result_for(url: url)).to eq([false, { error_code: :misconfigured }])
        end
      end

      it "keeps the credentials of an unusable url out of what the check reports" do
        check = described_class.new("name", url: "http://healthcheck:s3cr et@127.0.0.1:9200")
        check.run

        expect(check.to_hash.to_s + check.public_diagnostics.to_s).to_not include("s3cr")
        expect(check.public_diagnostics).to eq(error_code: :misconfigured)
        expect(check.details).to eq("invalid Elasticsearch client configuration")
      end
    end

    context "with a real client answered by a local server" do
      [401, 403, 404, 500, 503].each do |status|
        it "reports a #{status} answer without a code" do
          answering(status) do |url|
            check = described_class.new("name", url: url)
            check.run
            expect([check.status, check.public_diagnostics, check.details]).to match([false, {}, include(status.to_s)])
          end
        end
      end

      it "reports an answer from a server that is not Elasticsearch without a code" do
        answering(200, product: false) do |url|
          check = described_class.new("name", url: url)
          check.run

          expect([check.status, check.public_diagnostics, check.details]).to match([false, {}, include("Elasticsearch")])
        end
      end
    end

    it "reports an argument the client constructor rejects as misconfigured" do
      allow(Elasticsearch::Client).to receive(:new).and_raise(ArgumentError, "private context")

      expect(result_for(url: "http://127.0.0.1:9200")).to eq([false, { error_code: :misconfigured }])
    end

    it "reports a missing elasticsearch gem as misconfigured, even though the hook cannot resolve the client constants" do
      hide_const("Elasticsearch")
      hide_const("Elastic")
      hide_const("Faraday")
      check = described_class.new("name", {})
      allow(check).to receive(:require).with("elasticsearch").and_raise(LoadError, "cannot load such file -- elasticsearch")
      check.run

      expect([check.status, check.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
    end

    it "rejects a duck-typed client without calling it" do
      impostor = Object.new
      allow(impostor).to receive(:cluster).and_return(cluster)

      expect(result_for(client: impostor)).to eq([false, { error_code: :misconfigured }])
      expect(impostor).not_to have_received(:cluster)
    end

    [401, 403].each do |status|
      it "withholds the code for a borrowed client receiving HTTP #{status}" do
        answering(status) do |url|
          client = Elasticsearch::Client.new(url: url, request_timeout: 1)
          expect(result_for(client: client)).to eq([false, {}])
        end
      end
    end

    it "reports a failure it does not recognise without a code" do
      allow(cluster).to receive(:health).and_raise("boom")
      allow(Elasticsearch::Client).to receive(:new).and_return(client)
      check = described_class.new("name", {})
      check.run

      expect([check.status, check.public_diagnostics]).to eq([false, {}])
    end

    it "does not call a stray ArgumentError from the probe a misconfiguration" do
      allow(cluster).to receive(:health).and_raise(ArgumentError, "bug elsewhere")
      allow(Elasticsearch::Client).to receive(:new).and_return(client)
      check = described_class.new("name", {})
      check.run

      expect(check.public_diagnostics).to eq({})
    end
  end
end
