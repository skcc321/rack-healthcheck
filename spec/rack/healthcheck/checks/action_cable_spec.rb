# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "websocket/driver"

RSpec.describe Rack::Healthcheck::Checks::ActionCable do
  def result_of(check)
    check.run
    outcome(check)
  end

  def outcome(check)
    [check.status, check.public_diagnostics]
  end

  {
    "HTTP URL" => { url: "https://example.test/cable" },
    "URL with user info" => { url: "ws://user@example.test/cable" },
    "URL with a fragment" => { url: "ws://example.test/cable#fragment" },
    "invalid port" => { url: "ws://example.test:65536/cable" },
    "multiline origin" => { origin: "http://example.test\r\nExtra: value" },
    "zero timeout" => { timeout: 0 },
    "infinite timeout" => { timeout: Float::INFINITY }
  }.each do |label, overrides|
    it "reports misconfigured for #{label}" do
      check = described_class.new("Cable", { url: "ws://127.0.0.1/cable" }.merge(overrides))
      expect(result_of(check)).to eq([false, { error_code: :misconfigured }])
    end
  end

  it "reports an unavailable client library as misconfigured" do
    check = described_class.new("Cable", { url: "ws://127.0.0.1/cable" })
    allow(check).to receive(:require).with("websocket/driver").and_raise(LoadError)
    expect(result_of(check)).to eq([false, { error_code: :misconfigured }])
  end

  it "reports a refused connection as a connection error" do
    port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    check = described_class.new("Cable", { url: "ws://127.0.0.1:#{port}/cable" })
    expect(result_of(check)).to eq([false, { error_code: :connection_error }])
  end

  it "stops waiting for a silent server when the probe deadline expires" do
    stub_const("Rack::Timeout", Class.new)
    TCPServer.open("127.0.0.1", 0) do |server|
      check = described_class.new("Cable", { url: "ws://127.0.0.1:#{server.addr[1]}/cable", timeout: 0.2 })
      expect(result_of(check)).to eq([false, { error_code: :timeout }])
    end
  end

  it "keeps a welcome when the same response also contains a heartbeat" do
    check = with_peer { |io| send_messages(io, ['{"type":"ping"}', '{"type":"welcome"}', '{"type":"ping"}']) }
    expect(outcome(check)).to eq([true, {}])
  end

  it "rejects a welcome without the negotiated Action Cable subprotocol" do
    check = with_peer { |io| send_messages(io, ['{"type":"welcome"}'], protocols: []) }
    expect(outcome(check)).to eq([false, {}])
  end

  it "rejects a non-JSON message without exposing peer text" do
    check = with_peer { |io| send_messages(io, ["not JSON"]) }
    expect(outcome(check)).to eq([false, {}])
    expect(check.details).to eq("Action Cable connection not accepted")
  end

  it "rejects an oversized welcome even when it is valid JSON" do
    check = with_peer { |io| send_messages(io, [JSON.generate(type: "welcome", extra: "a" * (64 * 1024))]) }
    expect(outcome(check)).to eq([false, {}])
  end

  it "does not accept an untrusted TLS peer or publish its certificate error" do
    check = with_peer(scheme: "wss") do |io|
      tls = OpenSSL::SSL::SSLSocket.new(io, self_signed_context)
      tls.accept
      send_messages(tls, ['{"type":"welcome"}'])
    rescue OpenSSL::SSL::SSLError
      # The client rejected our certificate before exchanging WebSocket bytes.
    ensure
      tls&.close
    end
    expect(outcome(check)).to eq([false, {}])
    expect(check.details).to include("certificate verify failed")
  end

  def self_signed_context
    key = OpenSSL::PKey::EC.generate("prime256v1")
    OpenSSL::SSL::SSLContext.new.tap do |context|
      context.cert = certificate_for(key)
      context.key = key
    end
  end

  def certificate_for(key)
    cert = OpenSSL::X509::Certificate.new
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=127.0.0.1")
    cert.public_key = key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 60
    cert.sign(key, OpenSSL::Digest.new("SHA256"))
    cert
  end

  def with_peer(scheme: "ws")
    TCPServer.open("127.0.0.1", 0) do |server|
      peer = Thread.new do
        io = server.accept
        yield io
      ensure
        io&.close
      end
      begin
        check = described_class.new("Cable", { url: "#{scheme}://127.0.0.1:#{server.addr[1]}/cable", timeout: 1 })
        check.run
        check
      ensure
        peer.join(2) || peer.kill.join
      end
    end
  end

  def send_messages(io, messages, protocols: ["actioncable-v1-json"])
    buffer = StringIO.new
    driver = WebSocket::Driver.server(buffer, protocols: protocols)
    driver.on(:connect) do
      driver.start
      messages.each { |message| driver.text(message) }
      io.write(buffer.string)
    end
    driver.parse(io.readpartial(4096)) while buffer.string.empty?
  end
end
