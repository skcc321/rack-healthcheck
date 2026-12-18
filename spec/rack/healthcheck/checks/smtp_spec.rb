# frozen_string_literal: true

require "spec_helper"
require "openssl"
require "socket"
require "rack/healthcheck/checks/smtp"

RSpec.describe Rack::Healthcheck::Checks::Smtp do
  let(:server) { TCPServer.new("127.0.0.1", 0) }
  let(:port) { server.local_address.ip_port }
  let(:options) { { host: "127.0.0.1", port: port, transport: :plain, helo: "probe.local" } }

  after do
    server.close unless server.closed?
    @worker&.kill
    @worker&.join
  end

  def serve(&block)
    listener = server
    @worker = Thread.new do
      socket = listener.accept
      block.call(socket)
    ensure
      socket&.close
    end
  end

  def run_check(**overrides)
    described_class.new("smtp", options.merge(overrides)).tap(&:run)
  end

  def expect_failure(check, diagnostics)
    expect(check.status).to be(false)
    expect(check.public_diagnostics).to eq(diagnostics)
    expect(check.details).to eq("SMTP probe failed")
    expect(check.to_hash).not_to have_key(:url)
  end

  def self_signed_context
    key = OpenSSL::PKey::EC.generate("prime256v1")
    OpenSSL::SSL::SSLContext.new.tap do |context|
      context.cert = self_signed_certificate(key)
      context.key = key
    end
  end

  def self_signed_certificate(key)
    certificate = OpenSSL::X509::Certificate.new
    certificate.version = 2
    certificate.serial = 1
    certificate.subject = certificate.issuer = OpenSSL::X509::Name.parse("/CN=loopback-fixture")
    certificate.public_key = key
    now = Time.now
    certificate.not_before = now - 60
    certificate.not_after = now + 60
    certificate.sign(key, OpenSSL::Digest.new("SHA256"))
    certificate
  end

  it "negotiates with SMTP, cleans up, and does not submit mail" do
    serve do |socket|
      socket.write("220 fixture ESMTP\r\n")
      ehlo = socket.gets
      socket.write("250-fixture\r\n250 STARTTLS\r\n")
      quit = socket.gets
      socket.write("221 bye\r\n")
      [ehlo, quit, socket.read]
    end

    check = run_check
    expect(check.status).to be(true)
    expect(check.public_diagnostics).to be_empty
    expect(@worker.value).to eq(["EHLO probe.local\r\n", "QUIT\r\n", ""])
  end

  it "does not silently downgrade required STARTTLS" do
    serve do |socket|
      socket.write("220 fixture ESMTP\r\n")
      ehlo = socket.gets
      socket.write("250 fixture\r\n")
      [ehlo, socket.read]
    end

    expect_failure(run_check(transport: :starttls), {})
    expect(@worker.value).to eq(["EHLO probe.local\r\n", ""])
  end

  it "withholds protocol errors and does not expose the reply" do
    serve { |socket| socket.write("530 private fixture text\r\n") }

    expect_failure(run_check, {})
  end

  it "withholds a non-SMTP reply" do
    serve { |socket| socket.write("HTTP/1.1 200 OK\r\n\r\n") }

    expect_failure(run_check, {})
  end

  it "reports a refused TCP connection" do
    Socket.open(:INET, :STREAM) do |bound_without_listening|
      bound_without_listening.bind(Socket.sockaddr_in(0, "127.0.0.1"))
      expect_failure(run_check(port: bound_without_listening.local_address.ip_port), { error_code: :connection_error })
    end
  end

  it "reports a plain socket read timeout" do
    stub_const("Rack::Healthcheck::Checks::Base::TIMEOUT", 0.1)
    serve(&:read)

    expect_failure(run_check, { error_code: :timeout })
    expect(@worker.value).to eq("")
  end

  it "cuts off an unfinished multiline greeting before the individual read timeout" do
    stub_const("Rack::Healthcheck::Checks::Smtp::SESSION_TIMEOUT", 0.2)
    serve do |socket|
      socket.write("220-fixture\r\n")
      socket.read
    end

    check = run_check
    expect_failure(check, { error_code: :timeout })
    expect(check.elapsed_time).to be < 2
    expect(@worker.value).to eq("")
  end

  it "withholds an implicit TLS failure" do
    serve do |socket|
      socket.readpartial(1)
      socket.write("220 plain-text fixture\r\n")
    end

    expect_failure(run_check(transport: :tls), {})
  end

  %i[tls starttls].each do |transport|
    it "does not trust an untrusted certificate with #{transport}" do
      context = self_signed_context
      serve do |socket|
        if transport == :starttls
          socket.write("220 fixture ESMTP\r\n")
          socket.gets
          socket.write("250-fixture\r\n250 STARTTLS\r\n")
          socket.gets
          socket.write("220 upgrade\r\n")
        end

        tls = OpenSSL::SSL::SSLSocket.new(socket, context)
        tls.accept
        :accepted
      rescue OpenSSL::SSL::SSLError
        :rejected
      ensure
        tls&.close
      end

      expect_failure(run_check(transport: transport), {})
      expect(@worker.value).to eq(:rejected)
    end
  end

  [{ host: nil }, { port: "25" }, { transport: nil }, { helo: "host\r\nINVALID" }, { username: "unused" }].each do |bad|
    it "rejects invalid or unsupported #{bad.keys.first} configuration before connecting" do
      expect_failure(run_check(**bad), { error_code: :misconfigured })
      expect(server.accept_nonblock(exception: false)).to eq(:wait_readable)
    end
  end

  it "reports a missing optional net-smtp dependency without exposing the error" do
    check = described_class.new("smtp", options)
    allow(check).to receive(:require).with("net/smtp").and_raise(LoadError, "private fixture text")
    check.run

    expect_failure(check, { error_code: :misconfigured })
  end
end
