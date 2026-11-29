# frozen_string_literal: true

require "spec_helper"
require "socket"

RSpec.describe Rack::Healthcheck::Checks, "modular HTTP check" do
  def serve_once(server, reply, stall)
    socket = server.accept
    while (line = socket.gets)
      break if line == "\r\n"
    end
    socket.write(reply)
    Queue.new.pop if stall
  ensure
    socket&.close
  end

  def with_upstream(reply, stall: false)
    server = TCPServer.new("127.0.0.1", 0)
    worker = Thread.new { serve_once(server, reply, stall) }
    yield "http://127.0.0.1:#{server.addr[1]}/private?key=raw-query"
  ensure
    worker&.kill&.join
    server&.close
  end

  it "runs an explicit app-owned callable each time, not during construction" do
    calls = 0
    check = described_class::HTTP.new("upstream") do
      calls += 1
      [201, "raw-body"]
    end

    expect(calls).to eq(0)
    2.times { check.run }
    expect(calls).to eq(2)
    expect(check.to_hash).to include(status: true)
    expect(check.http_result).to eq(http_status: 201)
  end

  it "requires exactly one source" do
    expect { described_class::HTTP.new("upstream") }.to raise_error(ArgumentError, /exactly one/)
    expect do
      described_class::HTTP.new("upstream", url: "http://localhost/") { [200, nil] }
    end.to raise_error(ArgumentError, /exactly one/)
  end

  it "rejects an invalid callable response without reporting a status" do
    check = described_class::HTTP.new("upstream") { ["200 private", "raw-body"] }
    check.run

    expect(check.to_hash).to include(status: false)
    expect(check.http_result).to eq(error_code: "invalid_response")
  end

  it "accepts a real 204 without requiring a response body" do
    with_upstream("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n") do |url|
      check = described_class::HTTP.new("upstream", url: url)
      check.run

      expect(check.to_hash).to include(status: true)
      expect(check.http_result).to eq(http_status: 204)
    end
  end

  it "reports a redirect as an unexpected status without following it" do
    with_upstream("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/private\r\nContent-Length: 0\r\n\r\n") do |url|
      check = described_class::HTTP.new("upstream", url: url)
      check.run

      expect(check.to_hash).to include(status: false)
      expect(check.http_result).to eq(http_status: 302, error_code: "unexpected_status")
    end
  end

  it "accepts an explicitly expected non-2xx status" do
    check = described_class::HTTP.new("upstream", expected_status: 404) { [404, nil] }
    check.run

    expect(check.to_hash).to include(status: true)
    expect(check.http_result).to eq(http_status: 404)
  end

  it "checks the body of a real response only after the status matches" do
    with_upstream("HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nraw-body") do |url|
      assertion = ->(body) { body == "ready" }
      check = described_class::HTTP.new("upstream", url: url, expected_status: 200..204, body_assertion: assertion)
      check.run

      expect(check.http_result).to eq(http_status: 200, error_code: "body_assertion_failed")
    end
  end

  it "skips the body predicate when the status does not match" do
    assertion = ->(_body) { raise "must not run" }
    check = described_class::HTTP.new("upstream", body_assertion: assertion) { [500, "raw-body"] }
    check.run

    expect(check.http_result).to eq(http_status: 500, error_code: "unexpected_status")
  end

  it "does not report an assertion exception as a transport failure" do
    assertion = ->(_body) { raise IOError, "raw-exception" }
    check = described_class::HTTP.new("upstream", body_assertion: assertion) { [200, nil] }
    check.run

    expect(check.http_result).to eq(http_status: 200, error_code: "body_assertion_failed")
  end

  it "passes the callable's body to the predicate" do
    assertion = ->(body) { body == "ready" }
    check = described_class::HTTP.new("upstream", body_assertion: assertion) { [200, "ready"] }
    check.run

    expect(check.to_hash).to include(status: true)
    expect(check.http_result).to eq(http_status: 200)
  end

  it "drops a previous response status when the app-owned request raises" do
    reply = -> { [200, nil] }
    check = described_class::HTTP.new("upstream") { reply.call }
    check.run
    expect(check.http_result).to eq(http_status: 200)

    reply = -> { raise IOError, "raw-exception" }
    check.run
    expect(check.to_hash).to include(status: false)
    expect(check.http_result).to eq(error_code: "transport_error")
  end

  it "reports a real read timeout without a status when no headers arrived" do
    stub_const("Rack::Healthcheck::Checks::Base::TIMEOUT", 0.25)
    with_upstream("", stall: true) do |url|
      check = described_class::HTTP.new("upstream", url: url)
      check.run

      expect(check.http_result).to eq(error_code: "timeout")
    end
  end

  it "preserves the status when a real response stalls after sending headers" do
    stub_const("Rack::Healthcheck::Checks::Base::TIMEOUT", 0.25)
    with_upstream("HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n", stall: true) do |url|
      check = described_class::HTTP.new("upstream", url: url)
      check.run

      expect(check.http_result).to eq(http_status: 200, error_code: "timeout")
      expect(check.to_hash).to include(status: false)
    end
  end

  it "rejects a truncated body rather than reporting a healthy response" do
    with_upstream("HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nshort") do |url|
      check = described_class::HTTP.new("upstream", url: url)
      check.run

      expect(check.http_result).to eq(http_status: 200, error_code: "transport_error")
      expect(check.to_hash).to include(status: false)
    end
  end

  it "reports app-owned timeouts without reflecting the exception" do
    check = described_class::HTTP.new("upstream") { raise Timeout::Error, "raw-exception" }
    check.run

    expect(check.http_result).to eq(error_code: "timeout")
  end

  ["/relative", "https:///missing-host", "ftp://upstream/", "https://secret@upstream/", "http://upstream:70000/"].each do |url|
    it "rejects unsupported configured URL #{url.inspect} at construction" do
      expect { described_class::HTTP.new("upstream", url: url) }.to raise_error(ArgumentError, /absolute HTTP/)
    end
  end

  it "rejects an unsupported status policy at construction" do
    expect do
      described_class::HTTP.new("upstream", expected_status: [200]) { [200, nil] }
    end.to raise_error(ArgumentError, /expected_status/)
  end

  it "rejects a non-callable body predicate at construction" do
    expect do
      described_class::HTTP.new("upstream", body_assertion: "ready") { [200, nil] }
    end.to raise_error(ArgumentError, /body_assertion/)
  end
end
