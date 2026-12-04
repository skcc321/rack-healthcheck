# frozen_string_literal: true

require "spec_helper"
require "one_signal"
require "socket"

# Runs the check through the real one_signal gem and Net::HTTP against loopback sockets, because there is no server to
# test with. Only the gem's own settings are changed (its base URI, key and timeouts, restored after each example), so
# nothing leaves the machine; the key is made up.
describe Rack::Healthcheck::Checks::OneSignal, "against loopback" do
  let(:sdk) { OneSignal::OneSignal }
  let(:app_id) { "test-app" }
  let(:config) { { app_id: app_id, optional: true, url: "https://dashboard.invalid" } }
  let(:check) { described_class.new("OneSignal", config) }
  let(:requests) { Queue.new }
  let(:closed_port) { TCPServer.open("127.0.0.1", 0) { |socket| socket.addr[1] } }

  around do |example|
    original = [base_uri, sdk.user_auth_key, sdk.open_timeout, sdk.read_timeout]
    sdk.user_auth_key = "loopback-test-key"
    sdk.open_timeout = sdk.read_timeout = 0.25
    point_at(closed_port)
    example.run
  ensure
    self.base_uri, sdk.user_auth_key, sdk.open_timeout, sdk.read_timeout = original
  end

  # The gem keeps its base URI in a class variable and offers no setter.
  def base_uri
    sdk.class_variable_get("@@base_uri")
  end

  def base_uri=(value)
    sdk.class_variable_set("@@base_uri", value) # rubocop:disable Style/ClassVars -- the gem has no setter
  end

  def point_at(port, scheme: "http")
    self.base_uri = "#{scheme}://127.0.0.1:#{port}/api/v1"
  end

  # Answers every connection as the handler says, on a free loopback port, while the example block runs.
  def serve(handler, scheme: "http")
    listener = TCPServer.new("127.0.0.1", 0)
    point_at(listener.addr[1], scheme: scheme)
    workers = []
    acceptor = accept_with(listener, handler, workers)
    yield listener.addr[1]
  ensure
    acceptor&.kill&.join
    workers&.each { |worker| worker.kill.join }
    listener&.close
  end

  def accept_with(listener, handler, workers)
    Thread.new { loop { workers << Thread.new(listener.accept, &handler) } }
  end

  def read_request(client)
    request = +""
    request << client.readpartial(4096) until request.include?("\r\n\r\n")
    requests << request
  end

  # A server that sends this answer after reading the request, or nothing when it is nil, and closes.
  def answer(text)
    lambda do |client|
      read_request(client)
      client.write(text) if text
    rescue EOFError, SystemCallError
      nil
    ensure
      client.close
    end
  end

  # A server that sends this answer after reading the request and then never says another word.
  def stall_after(text)
    lambda do |client|
      read_request(client)
      client.write(text)
      sleep
    rescue EOFError, SystemCallError
      nil
    ensure
      client.close
    end
  end

  def outcome
    check.run
    [check.status, check.public_diagnostics]
  end

  # The error the gem raised, which the check classified.
  def raised_error
    allow(OneSignal::App).to receive(:get).and_wrap_original do |operation, **options|
      operation.call(**options)
    rescue StandardError => e
      @raised = e
      raise
    end
    yield
    @raised
  end

  def failing_with(error_class, diagnostics)
    error = raised_error { expect(outcome).to eq([false, diagnostics]) }

    expect(error).to be_a(error_class)
    error
  end

  it "uses the configured app ID and the host application's SDK key without changing the check's config" do
    serve(answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")) do
      expect(outcome).to eq([true, {}])
    end
    expect(requests.pop(true)).to include("GET /api/v1/apps/test-app HTTP/1.1", "Authorization: Basic loopback-test-key")
    expect(check.config).to equal(config)
    expect([check.optional, check.url]).to eq([true, "https://dashboard.invalid"])
  end

  # The hook itself cannot resolve the gem's constants here; Base falls back to the default rules, which know LoadError.
  it "reports a gem that cannot be loaded as misconfigured" do
    hide_const("OneSignal")
    allow(check).to receive(:require).with("one_signal").and_raise(LoadError, "cannot load such file -- one_signal")

    expect(outcome).to eq([false, { error_code: :misconfigured }])
  end

  it "reports a refused TCP connection as connection_error" do
    failing_with(Errno::ECONNREFUSED, error_code: :connection_error)
  end

  it "reports a stalled TLS handshake, an opening timeout, as timeout" do
    serve(->(_client) { sleep }, scheme: "https") do
      failing_with(Net::OpenTimeout, error_code: :timeout)
    end
  end

  context "with an app ID the SDK cannot put in a request URI" do
    let(:app_id) { "bad app id" }

    it "reports misconfigured" do
      failing_with(URI::InvalidURIError, error_code: :misconfigured)
    end
  end

  [204, 302, 400, 401, 403, 404, 407, 429, 503].each do |status|
    it "fails without a code for an HTTP #{status} answer" do
      serve(answer("HTTP/1.1 #{status} Local\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")) do
        error = failing_with(OneSignal::OneSignalError, {})

        expect(error.http_status).to eq(status.to_s)
      end
    end
  end

  it "fails without a code when the body of a 403 never arrives (a read timeout after a status)" do
    serve(stall_after("HTTP/1.1 403 Forbidden\r\nContent-Length: 10\r\n\r\n")) do
      failing_with(Net::ReadTimeout, {})
    end
  end

  it "fails without a code for the same read timeout when the server sends no status" do
    serve(stall_after("")) do
      failing_with(Net::ReadTimeout, {})
    end
  end

  it "fails without a code when a chunked 403 body is cut off" do
    serve(answer("HTTP/1.1 403 Forbidden\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nno")) do
      failing_with(EOFError, {})
    end
  end

  it "fails without a code for a server that does not speak HTTP" do
    serve(answer("not an HTTP response\r\n\r\n")) do
      failing_with(Net::HTTPBadResponse, {})
    end
  end

  it "fails without a code when the server closes the connection without answering" do
    serve(answer(nil)) do
      failing_with(EOFError, {})
    end
  end

  it "replaces the code of an earlier failure when the next one is withheld" do
    expect(outcome).to eq([false, { error_code: :connection_error }])
    serve(answer("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")) do
      expect(outcome).to eq([false, {}])
    end
  end

  # Known limit, kept visible: Net::HTTP retries an idempotent GET once after EOFError, and an error from the
  # retry does not link back to the first failure, so the cut-off 403 can no longer be seen from the exception.
  it "reports connection_error when the retry after a cut-off 403 cannot reconnect" do
    listener = TCPServer.new("127.0.0.1", 0)
    point_at(listener.addr[1])
    server = Thread.new do
      client = listener.accept
      listener.close # the retry then finds nobody listening, whatever the timing
      read_request(client)
      client.write("HTTP/1.1 403 Forbidden\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nno")
      client.close
    end

    error = raised_error { expect(outcome).to eq([false, { error_code: :connection_error }]) }

    expect(error).to be_a(Errno::ECONNREFUSED)
  ensure
    server&.join
    listener&.close
  end

  # An HTTPS request goes through a CONNECT to the proxy named by http_proxy (Net::HTTP reads that one for HTTPS
  # too). Loopback hosts bypass a proxy, so the target is a .invalid name (reserved, it never resolves; at most the
  # lookup for the proxy bypass is attempted, and no request is sent to it). Net::HTTP raises
  # a refusal as an HTTPExceptions error that the gem does not wrap.
  context "when a proxy refuses the CONNECT request" do
    let(:proxy_variables) { %w[http_proxy HTTP_PROXY https_proxy HTTPS_PROXY no_proxy NO_PROXY] }

    around do |example|
      saved = ENV.values_at(*proxy_variables)
      example.run
    ensure
      proxy_variables.zip(saved) { |name, value| ENV[name] = value }
    end

    {
      "302 Found" => Net::HTTPRetriableError,
      "403 Forbidden" => Net::HTTPClientException,
      "407 Proxy Authentication Required" => Net::HTTPClientException,
      "502 Bad Gateway" => Net::HTTPFatalError
    }.each do |status_line, error_class|
      it "fails without a code for #{status_line}" do
        serve(answer("HTTP/1.1 #{status_line}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")) do |port|
          self.base_uri = "https://onesignal-check.invalid/api/v1"
          %w[http_proxy HTTP_PROXY].each { |name| ENV[name] = "http://127.0.0.1:#{port}" }
          %w[no_proxy NO_PROXY].each { |name| ENV[name] = "" }
          failing_with(error_class, {})
        end
      end
    end
  end
end
