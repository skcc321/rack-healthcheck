# frozen_string_literal: true

require "spec_helper"
require "twilio-ruby"
require "faraday"
require "json"
require "socket"

# Runs the Twilio check through the real twilio-ruby client and Faraday against local sockets, because there is no
# Twilio server to test with. The client is pointed at them with a Faraday middleware that rewrites the request URL,
# so nothing leaves the machine; the credentials are made up.
describe Rack::Healthcheck::Checks::Twilio, "against a local fake server" do
  # Moves every request of the Twilio client to another base URL.
  rewrite = Class.new(Faraday::Middleware) do
    def initialize(app, base)
      super(app)
      @base = base
    end

    def call(env)
      env.url = URI("#{@base}#{env.url.request_uri}")
      @app.call(env)
    end
  end

  # Answers each connection once, as the block says, on a free loopback port.
  def serve(&)
    server = TCPServer.new("127.0.0.1", 0)
    threads << Thread.new do
      loop do
        Thread.new(server.accept, &)
      end
    rescue IOError
      nil
    end
    servers << server
    server.addr[1]
  end

  def http_answer(status, body)
    lambda do |socket|
      request = +""
      request << socket.readpartial(4096) until request.include?("\r\n\r\n")
      socket.write "HTTP/1.1 #{status} Answer\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" \
                   "Connection: close\r\n\r\n#{body}"
    rescue SystemCallError, IOError
      nil
    ensure
      socket.close
    end
  end

  let(:servers) { [] }
  let(:threads) { [] }
  let(:closed_port) { TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] } }

  after do
    servers.each(&:close)
    threads.each { |thread| thread.join(1) || thread.kill }
  end

  def point_twilio_at(base_url, timeout: 1, proxy: nil)
    http_client = Twilio::HTTP::Client.new(timeout: timeout)
    http_client.configure_connection do |connection|
      connection.use(rewrite, base_url)
      connection.proxy = proxy if proxy
    end
    allow(Twilio).to receive(:http_client).and_return(http_client)
  end

  # The check, with twilio-ruby sending to base_url; timeout is the client's open and read timeout.
  def outcome(base_url, account_sid: "ACtest", timeout: 1, proxy: nil)
    point_twilio_at(base_url, timeout: timeout, proxy: proxy)
    check = described_class.new("name", { account_sid: account_sid, auth_token: "token" })
    check.run
    [check.status, check.public_diagnostics]
  end

  define_method(:rewrite) { rewrite }

  context "when the server answers" do
    it "is healthy for a successful answer" do
      port = serve(&http_answer(200, { messages: [], next_page_uri: nil }.to_json))

      expect(outcome("http://127.0.0.1:#{port}")).to eq([true, {}])
    end

    {
      "401 (rejected login)" => [401, { code: 20_003, message: "Authenticate", status: 401 }],
      "403 (missing permission)" => [403, { code: 20_403, message: "Forbidden", status: 403 }],
      "404" => [404, { code: 20_404, message: "Not found", status: 404 }],
      "503" => [503, {}]
    }.each do |label, (status, body)|
      it "fails without a code for #{label}" do
        port = serve(&http_answer(status, body.to_json))

        expect(outcome("http://127.0.0.1:#{port}")).to eq([false, {}])
      end
    end

    it "raises RestError, the class that is withheld, for a rejected login" do
      port = serve(&http_answer(401, { code: 20_003, message: "Authenticate", status: 401 }.to_json))
      point_twilio_at("http://127.0.0.1:#{port}")

      expect { Twilio::REST::Client.new("ACtest", "token").messages.list(limit: 1) }
        .to raise_error(Twilio::REST::RestError, /\[HTTP 401\]/)
    end
  end

  context "when a proxy refuses the connection" do
    # An HTTPS request goes through a CONNECT to the proxy; a proxy that wants a login answers 407. Net::HTTP raises
    # that as Net::HTTPClientException, under Faraday::ConnectionFailed and not as a Twilio RestError.
    {
      "407 (proxy authentication required)" => "407 Proxy Authentication Required",
      "403 (proxy forbids the host)" => "403 Forbidden"
    }.each do |label, status_line|
      it "fails without a code for #{label}" do
        proxy = serve do |socket|
          socket.readpartial(4096)
          socket.write "HTTP/1.1 #{status_line}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
          socket.close
        end

        expect(outcome("https://twilio-check.invalid", proxy: "http://127.0.0.1:#{proxy}")).to eq([false, {}])
      end
    end

    it "raises the error that is withheld, under a connection error" do
      proxy = serve do |socket|
        socket.readpartial(4096)
        socket.write "HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        socket.close
      end
      point_twilio_at("https://twilio-check.invalid", proxy: "http://127.0.0.1:#{proxy}")

      expect { Twilio::REST::Client.new("ACtest", "token").messages.list(limit: 1) }.to raise_error(Twilio::REST::TwilioError) do |error|
        expect(error.cause).to be_a(Faraday::ConnectionFailed)
        expect(error.cause.cause).to be_a(Net::HTTPClientException)
      end
    end
  end

  context "when the server cannot be reached or understood" do
    it "reports a refused connection as connection_error" do
      expect(outcome("http://127.0.0.1:#{closed_port}")).to eq([false, { error_code: :connection_error }])
    end

    it "reports a server that never answers as timeout" do
      silent = serve do |socket|
        sleep 2
        socket.close
      end

      expect(outcome("http://127.0.0.1:#{silent}", timeout: 0.3)).to eq([false, { error_code: :timeout }])
    end

    it "reports an unresolvable host as connection_error" do
      expect(outcome("http://twilio-check.invalid")).to eq([false, { error_code: :connection_error }])
    end
  end

  context "when the server breaks the protocol" do
    it "reports a server that does not speak HTTP as connection_error" do
      port = serve do |socket|
        socket.write "garbage\r\n\r\n"
        socket.close
      end

      expect(outcome("http://127.0.0.1:#{port}")).to eq([false, { error_code: :connection_error }])
    end

    it "reports a dropped connection as connection_error" do
      port = serve do |socket|
        socket.readpartial(100)
        socket.close
      end

      expect(outcome("http://127.0.0.1:#{port}")).to eq([false, { error_code: :connection_error }])
    end

    it "reports a TLS handshake with a plain server as connection_error" do
      port = serve do |socket|
        socket.read(10)
        socket.close
      end

      expect(outcome("https://127.0.0.1:#{port}")).to eq([false, { error_code: :connection_error }])
    end
  end

  it "reports an account sid that cannot be part of the request URL as misconfigured" do
    expect(outcome("http://127.0.0.1:#{closed_port}", account_sid: "not a sid")).to eq([false, { error_code: :misconfigured }])
  end
end
