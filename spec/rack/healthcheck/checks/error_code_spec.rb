# frozen_string_literal: true

require "spec_helper"

describe Rack::Healthcheck::Checks::ErrorCode do
  let(:client_timeout) { Class.new(StandardError) }
  let(:client_connection) { Class.new(StandardError) }

  def wrapped(outer, inner)
    raise inner, "inner"
  rescue Exception # rubocop:disable Lint/RescueException
    begin
      raise outer, "outer"
    rescue StandardError => e
      e
    end
  end

  def classify(error, **rules)
    described_class.classify(error, **rules)
  end

  it "has a closed vocabulary" do
    expect(described_class::CODES).to eq(%i[timeout connection_error misconfigured])
  end

  {
    Timeout::Error => :timeout, Net::ReadTimeout => :timeout, IO::TimeoutError => :timeout, Errno::ETIMEDOUT => :timeout,
    Errno::ECONNREFUSED => :connection_error, Errno::ECONNRESET => :connection_error, SocketError => :connection_error,
    Errno::EHOSTUNREACH => :connection_error, Errno::EPIPE => :connection_error, IOError => :connection_error,
    EOFError => :connection_error, LoadError => :misconfigured
  }.each do |klass, code|
    it "classifies #{klass} as #{code}" do
      expect(classify(klass.new("private context"))).to eq(code)
    end
  end

  it "does not recognise other failures" do
    [RuntimeError, ArgumentError, NoMethodError, Net::HTTPBadResponse, OpenSSL::SSL::SSLError, Errno::ENOENT,
     Errno::EACCES, Errno::ENOSPC].each do |klass|
      expect(classify(klass.new("boom"))).to be_nil
    end
  end

  it "uses the classes a check passes in" do
    expect(classify(client_timeout.new, timeout: [client_timeout])).to eq(:timeout)
    expect(classify(client_connection.new, connection_error: [client_connection])).to eq(:connection_error)
    expect(classify(client_connection.new, misconfigured: [client_connection])).to eq(:misconfigured)
    expect(classify(client_connection.new)).to be_nil
  end

  it "prefers the root cause over the wrapper" do
    expect(classify(wrapped(client_connection, Net::ReadTimeout), connection_error: [client_connection])).to eq(:timeout)
    expect(classify(wrapped(client_connection, Errno::ECONNREFUSED), connection_error: [client_connection])).to eq(:connection_error)
  end

  it "falls back to the wrapper when the root cause is unknown" do
    expect(classify(wrapped(client_connection, RuntimeError), connection_error: [client_connection])).to eq(:connection_error)
  end

  describe "withhold:" do
    let(:auth_failure) { Class.new(StandardError) }

    it "publishes no code when a withheld class is the root cause of a connection wrapper" do
      error = wrapped(client_connection, auth_failure)

      expect(classify(error, connection_error: [client_connection], withhold: [auth_failure])).to be_nil
    end

    it "publishes no code when the withheld class is the outermost error over a network failure" do
      expect(classify(wrapped(auth_failure, Errno::ECONNREFUSED), withhold: [auth_failure])).to be_nil
    end

    it "withholds even when a stdlib timeout is also in the chain" do
      error = wrapped(auth_failure, Net::ReadTimeout)

      expect(classify(error, withhold: [auth_failure])).to be_nil
    end

    it "does not withhold unrelated failures" do
      expect(classify(wrapped(client_connection, Errno::ECONNREFUSED), connection_error: [client_connection],
                                                                       withhold: [auth_failure])).to eq(:connection_error)
    end

    it "keeps the previous result when nothing is withheld" do
      expect(classify(wrapped(client_connection, auth_failure), connection_error: [client_connection]))
        .to eq(:connection_error)
    end
  end

  it "recognises a missing library wrapped by a client error" do
    expect(classify(wrapped(client_connection, LoadError), connection_error: [client_connection])).to eq(:misconfigured)
  end

  it "never reads the message" do
    error = Errno::ECONNREFUSED.new
    allow(error).to receive(:message).and_raise("message must not be read")

    expect(classify(error)).to eq(:connection_error)
  end

  it "survives cause cycles and bounds the walk" do
    first = RuntimeError.new("a")
    second = RuntimeError.new("b")
    allow(first).to receive(:cause).and_return(second)
    allow(second).to receive(:cause).and_return(first)

    expect(classify(first)).to be_nil

    chain = (1..20).reduce(Timeout::Error.new("deep")) do |inner, _|
      outer = RuntimeError.new("wrap")
      allow(outer).to receive(:cause).and_return(inner)
      outer
    end
    expect(classify(chain)).to be_nil
  end

  it "ignores a non-exception" do
    expect(classify(nil)).to be_nil
    expect(classify("timeout")).to be_nil
  end
end
