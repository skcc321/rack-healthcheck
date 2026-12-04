# frozen_string_literal: true

require "spec_helper"
require "elasticsearch"
require "socket"
require "uri"

# Runs the Elasticsearch check against a real single-node Elasticsearch without security. CI starts one from
# spec/compose.yaml; locally
#   docker compose -f spec/compose.yaml up --detach --wait elasticsearch
#   ELASTICSEARCH_TEST_URL=http://127.0.0.1:9200 bundle exec rspec spec/rack/healthcheck/checks/elasticsearch_server_spec.rb
# (set ELASTICSEARCH_TEST_PORT if 9200 is taken). Without ELASTICSEARCH_TEST_URL, or when nothing answers there, the
# examples skip with a message; in CI they never skip silently. The server runs without security, so a rejected
# login (401/403) is covered by the chain fixtures in elasticsearch_spec.rb only.
describe Rack::Healthcheck::Checks::Elasticsearch, "against a real server" do
  url = ENV["ELASTICSEARCH_TEST_URL"].to_s

  reachable = lambda do
    uri = URI(url)
    Socket.tcp(uri.host, uri.port, connect_timeout: 2, &:close)
    true
  rescue StandardError
    false
  end

  if url.empty? || !reachable.call
    it "needs a reachable ELASTICSEARCH_TEST_URL" do
      message = url.empty? ? "ELASTICSEARCH_TEST_URL is not set" : "nothing answers at ELASTICSEARCH_TEST_URL"
      raise "#{message}; it must be set and reachable in CI" if ENV["CI"]

      skip "#{message}; start the elasticsearch service in spec/compose.yaml to run the real-server examples"
    end
  else
    let(:base_url) { url }
    let(:uri) { URI(url) }

    def result_for(target)
      check = described_class.new("name", { url: target })
      check.run
      [check.status, check.public_diagnostics]
    end

    # A port nothing listens on: bound, read, released.
    def closed_port
      TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    end

    # Delay a single request before forwarding it to the real server, without depending on the server's load.
    def slow_proxy(delay)
      listener = TCPServer.new("127.0.0.1", 0)
      target = uri
      thread = Thread.new { relay_later(listener.accept, target, delay) }
      yield "http://127.0.0.1:#{listener.addr[1]}"
    ensure
      thread&.kill
      thread&.join
      listener&.close
    end

    # Elasticsearch ends a half-closed request without answering and keeps a connection open, so ask it to close.
    def relay_later(socket, target, delay)
      request = socket.readpartial(65_536).sub("\r\n\r\n", "\r\nConnection: close\r\n\r\n")
      sleep delay
      Socket.tcp(target.host, target.port) do |upstream|
        upstream.write(request)
        IO.copy_stream(upstream, socket)
      end
    rescue IOError, SystemCallError
      nil
    ensure
      socket.close
    end

    it "reports a healthy server as up, without a code" do
      expect(result_for(base_url)).to eq([true, {}])
    end

    it "reports a refused connection as connection_error" do
      expect(result_for("http://127.0.0.1:#{closed_port}")).to eq([false, { error_code: :connection_error }])
    end

    it "reports TLS spoken to the plain-HTTP server as connection_error" do
      expect(result_for("https://#{uri.host}:#{uri.port}")).to eq([false, { error_code: :connection_error }])
    end

    it "reports a server that is slower than the timeout as timeout" do
      stub_const("Rack::Healthcheck::Checks::Base::TIMEOUT", 0.5)
      slow_proxy(3) { |slow_url| expect(result_for(slow_url)).to eq([false, { error_code: :timeout }]) }
    end

    it "reports the same server, reached in time through the proxy, as up" do
      slow_proxy(0) { |proxy_url| expect(result_for(proxy_url)).to eq([true, {}]) }
    end

    # Elasticsearch answers a path it has no handler for with an error status; whichever one it is, no code.
    it "reports a path the server rejects as down, without a code" do
      check = described_class.new("name", { url: "#{base_url}/no-such-prefix" })
      check.run

      expect([check.status, check.public_diagnostics, check.details]).to match([false, {}, match(/\b4\d\d\b/)])
    end
  end
end
