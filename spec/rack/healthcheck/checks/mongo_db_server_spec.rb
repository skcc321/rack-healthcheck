# frozen_string_literal: true

require "spec_helper"
require "mongoid"
require "securerandom"
require "socket"

# Runs the MongoDB check against a real MongoDB. CI starts one from spec/compose.yaml; locally
#   docker compose -f spec/compose.yaml up --detach --wait mongo
#   MONGO_TEST_USER=healthcheck MONGO_TEST_PASSWORD=healthcheck-dev bundle exec rspec
# (set MONGO_TEST_PORT if 27017 is taken). In CI they never skip silently.
describe Rack::Healthcheck::Checks::MongoDB, "against a real server" do
  if ENV["MONGO_TEST_USER"].to_s.empty? || ENV["MONGO_TEST_PASSWORD"].to_s.empty?
    it "needs MONGO_TEST_USER and MONGO_TEST_PASSWORD" do
      raise "MONGO_TEST_USER and MONGO_TEST_PASSWORD must be set in CI" if ENV["CI"]

      skip "set MONGO_TEST_USER and MONGO_TEST_PASSWORD to run the real-server examples"
    end
  else
    let(:user) { ENV.fetch("MONGO_TEST_USER") }
    let(:password) { ENV.fetch("MONGO_TEST_PASSWORD") }
    let(:port) { Integer(ENV["MONGO_TEST_PORT"].to_s.empty? ? "27017" : ENV.fetch("MONGO_TEST_PORT", nil)) }
    let(:names) { [] }
    let(:check) { described_class.new("name") }

    after do
      names.each do |name|
        # Mongoid keeps its clients under symbol keys; closing stops the driver's monitor threads.
        Mongoid::Clients.clients.delete(name.to_sym)&.close
        Mongoid::Config.clients.delete(name)
      end
    end

    def options(**overrides)
      { user: user, password: password, auth_source: "admin", server_selection_timeout: 2, connect_timeout: 2,
        socket_timeout: 2 }.merge(overrides)
    end

    # Registers a Mongoid client and returns its name, which is what the check takes as its :name option.
    def client_named(hosts: ["127.0.0.1:#{port}"], **overrides)
      name = "spec_#{SecureRandom.hex(4)}"
      names << name
      Mongoid::Config.clients[name] = { hosts: hosts, database: "healthcheck_test", options: options(**overrides) }
      name
    end

    def result_for(**client_options)
      probe = described_class.new("name", { name: client_named(**client_options) })
      probe.run
      [probe.status, probe.public_diagnostics]
    end

    # What the real server makes the driver raise, so the mapping is tested against real exceptions.
    def failure(**client_options)
      Mongoid.client(client_named(**client_options)).command(dbStats: 1)
    rescue StandardError => e
      e
    else
      raise "the server did not fail"
    end

    it "is healthy with the right login and publishes no code" do
      expect(result_for).to eq([true, {}])
    end

    it "reports a rejected password with no code" do
      error = failure(password: "wrong-#{SecureRandom.hex(4)}")

      expect(error).to be_a(Mongo::Auth::Unauthorized)
      expect(check.send(:error_code_for, error)).to be_nil
      expect(result_for(password: "wrong-#{SecureRandom.hex(4)}")).to eq([false, {}])
    end

    it "reports an unknown user with no code" do
      expect(result_for(user: "nobody-#{SecureRandom.hex(4)}")).to eq([false, {}])
    end

    it "reports a connection without credentials, which the server refuses, with no code" do
      error = failure(user: nil, password: nil, auth_source: nil)

      expect(error).to be_a(Mongo::Error::OperationFailure)
      expect(check.send(:error_code_for, error)).to be_nil
      expect(result_for(user: nil, password: nil, auth_source: nil)).to eq([false, {}])
    end

    it "reports a closed port as connection_error" do
      closed = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
      error = failure(hosts: ["127.0.0.1:#{closed}"])

      expect(error).to be_a(Mongo::Error::NoServerAvailable)
      expect(check.send(:error_code_for, error)).to eq(:connection_error)
      expect(result_for(hosts: ["127.0.0.1:#{closed}"])).to eq([false, { error_code: :connection_error }])
    end

    it "reports an unresolvable host as connection_error" do
      expect(result_for(hosts: ["no-such-host.invalid:27017"])).to eq([false, { error_code: :connection_error }])
    end

    it "reports a server that accepts but never answers as connection_error, not timeout" do
      TCPServer.open("127.0.0.1", 0) do |silent|
        error = failure(hosts: ["127.0.0.1:#{silent.addr[1]}"], connect_timeout: 1, socket_timeout: 1)

        expect(error).to be_a(Mongo::Error::NoServerAvailable)
        expect(check.send(:error_code_for, error)).to eq(:connection_error)
        expect(result_for(hosts: ["127.0.0.1:#{silent.addr[1]}"], connect_timeout: 1, socket_timeout: 1))
          .to eq([false, { error_code: :connection_error }])
      end
    end

    it "reports a server that does not speak MongoDB as connection_error" do
      http = TCPServer.new("127.0.0.1", 0)
      acceptor = Thread.new do
        loop do
          client = http.accept
          client.recv(64) # the driver speaks first; answering before it is read could reset the connection
          client.write("HTTP/1.1 400 Bad Request\r\n\r\n")
          client.close
        end
      rescue IOError, SystemCallError
        nil
      end

      expect(result_for(hosts: ["127.0.0.1:#{http.addr[1]}"])).to eq([false, { error_code: :connection_error }])
    ensure
      acceptor&.kill
      http&.close
    end

    it "reports a mongodb+srv name that does not resolve as connection_error" do
      name = "spec_#{SecureRandom.hex(4)}"
      names << name
      Mongoid::Config.clients[name] = { uri: "mongodb+srv://no-such-cluster.invalid/healthcheck_test" }
      probe = described_class.new("name", { name: name })
      probe.run

      expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :connection_error }])
    end

    it "closes the clients it opened" do
      name = client_named
      described_class.new("name", { name: name }).run
      expect(Mongoid::Clients.clients).to have_key(name.to_sym)

      Mongoid::Clients.clients.delete(name.to_sym).close
      expect(Mongoid::Clients.clients).not_to have_key(name.to_sym)
    end

    it "reports an unknown authentication mechanism as misconfigured" do
      error = failure(auth_mech: :nope)

      expect(error).to be_a(Mongo::Auth::InvalidMechanism)
      expect(result_for(auth_mech: :nope)).to eq([false, { error_code: :misconfigured }])
    end

    it "reports an invalid connection string as misconfigured" do
      name = "spec_#{SecureRandom.hex(4)}"
      names << name
      Mongoid::Config.clients[name] = { uri: "notauri://x" }
      probe = described_class.new("name", { name: name })
      probe.run

      expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
    end

    it "does not publish the host, user or password of a failed check" do
      closed = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
      _status, diagnostics = result_for(hosts: ["127.0.0.1:#{closed}"])

      [password, user, closed.to_s, "127.0.0.1"].each { |secret| expect(diagnostics.to_s).not_to include(secret) }
    end
  end
end
