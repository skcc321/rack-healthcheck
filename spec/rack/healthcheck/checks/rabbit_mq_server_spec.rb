# frozen_string_literal: true

require "spec_helper"
require "bunny"
require "logger"
require "securerandom"
require "socket"

# Runs the RabbitMQ check against a real RabbitMQ. CI starts one from spec/compose.yaml; locally
#   docker compose -f spec/compose.yaml up --detach --wait rabbitmq
#   RABBITMQ_TEST_USER=healthcheck RABBITMQ_TEST_PASSWORD=healthcheck-dev bundle exec rspec
# (set RABBITMQ_TEST_PORT if 5672 is taken). In CI they never skip silently.
describe Rack::Healthcheck::Checks::RabbitMQ, "against a real server" do
  if ENV["RABBITMQ_TEST_USER"].to_s.empty? || ENV["RABBITMQ_TEST_PASSWORD"].to_s.empty?
    it "needs RABBITMQ_TEST_USER and RABBITMQ_TEST_PASSWORD" do
      raise "RABBITMQ_TEST_USER and RABBITMQ_TEST_PASSWORD must be set in CI" if ENV["CI"]

      skip "set RABBITMQ_TEST_USER and RABBITMQ_TEST_PASSWORD to run the real-server examples"
    end
  else
    let(:user) { ENV.fetch("RABBITMQ_TEST_USER") }
    let(:password) { ENV.fetch("RABBITMQ_TEST_PASSWORD") }
    let(:port) { Integer(ENV.fetch("RABBITMQ_TEST_PORT", "5672")) }
    let(:check) { described_class.new("name", {}) }

    def options(**overrides)
      { hosts: ["127.0.0.1"], port: port, user: user, pass: password, connection_timeout: 3, read_timeout: 3,
        logger: Logger.new(nil), automatically_recover: false }.merge(overrides)
    end

    def result_for(**overrides)
      probe = described_class.new("name", options(**overrides))
      probe.run
      [probe.status, probe.public_diagnostics]
    end

    # What the real server makes Bunny raise, so the mapping is tested against real exceptions.
    def failure(**overrides)
      Bunny.new(options(**overrides)).start
    rescue StandardError => e
      e
    else
      raise "the server did not fail"
    end

    it "is healthy with the right login and publishes no code" do
      expect(result_for).to eq([true, {}])
    end

    it "reports a rejected password with no code" do
      error = failure(pass: "wrong-#{SecureRandom.hex(4)}")

      expect(error).to be_a(Bunny::PossibleAuthenticationFailureError)
      expect(check.send(:error_code_for, error)).to be_nil
      expect(result_for(pass: "wrong-#{SecureRandom.hex(4)}")).to eq([false, {}])
    end

    it "reports a virtual host that does not exist as unhealthy with no code" do
      vhost = "missing-#{SecureRandom.hex(4)}"

      expect(result_for(vhost: vhost)).to eq([false, {}])
    end

    it "reports a virtual host that does not exist as unhealthy with no code when Bunny recovers automatically" do
      vhost = "missing-#{SecureRandom.hex(4)}"

      expect(result_for(vhost: vhost, automatically_recover: true)).to eq([false, {}])
    end

    it "reports an unknown user with no code" do
      expect(result_for(user: "nobody-#{SecureRandom.hex(4)}")).to eq([false, {}])
    end

    it "reports a closed port as connection_error" do
      closed = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
      error = failure(port: closed)

      expect(chain_of(error)).to eq([Bunny::TCPConnectionFailedForAllHosts, Bunny::HostListDepleted,
                                     Bunny::TCPConnectionFailed, Errno::ECONNREFUSED])
      expect(check.send(:error_code_for, error)).to eq(:connection_error)
      expect(result_for(port: closed)).to eq([false, { error_code: :connection_error }])
    end

    it "reports an unresolvable host as connection_error, not a separate DNS code" do
      expect(result_for(hosts: ["no-such-host.invalid"])).to eq([false, { error_code: :connection_error }])
    end

    it "reports a server that does not speak AMQP as connection_error" do
      http = TCPServer.new("127.0.0.1", 0)
      acceptor = Thread.new do
        loop do
          client = http.accept
          client.recv(8) # the AMQP protocol header; answering before it is read could reset the connection
          client.write("HTTP/1.1 400 Bad Request\r\n\r\n")
          client.close
        end
      rescue IOError, SystemCallError
        nil
      end
      error = failure(port: http.addr[1])

      expect(error).to be_a(AMQ::Protocol::FrameTypeError)
      expect(check.send(:error_code_for, error)).to eq(:connection_error)
      expect(result_for(port: http.addr[1])).to eq([false, { error_code: :connection_error }])
    ensure
      acceptor&.kill
      http&.close
    end

    it "reports a TLS handshake against the plain port as connection_error" do
      error = failure(tls: true)

      expect(error).to be_a(OpenSSL::SSL::SSLError)
      expect(result_for(tls: true)).to eq([false, { error_code: :connection_error }])
    end

    it "reports a TLS certificate that cannot be read as misconfigured" do
      error = failure(tls: true, tls_cert: "/nonexistent.pem", tls_key: "/nonexistent.key")

      expect(check.send(:error_code_for, error)).to eq(:misconfigured)
      expect(result_for(tls: true, tls_cert: "/nonexistent.pem", tls_key: "/nonexistent.key"))
        .to eq([false, { error_code: :misconfigured }])
    end

    it "reports a server that accepts but never answers as a connection failure" do
      TCPServer.open("127.0.0.1", 0) do |silent|
        error = failure(port: silent.addr[1], read_timeout: 1, connection_timeout: 1)

        expect(error).to be_a(AMQ::Protocol::EmptyResponseError)
        expect(check.send(:error_code_for, error)).to eq(:connection_error)
        expect(result_for(port: silent.addr[1], read_timeout: 1, connection_timeout: 1))
          .to eq([false, { error_code: :connection_error }])
      end
    end

    it "reports a connect that never completes as timeout" do
      skip "needs Linux listen backlog behaviour" unless RUBY_PLATFORM.include?("linux")

      server = TCPServer.new("127.0.0.1", 0)
      server.listen(1)
      port = server.addr[1]
      fillers = Array.new(6) do
        Socket.new(:INET, :STREAM).tap do |socket|
          socket.connect_nonblock(Socket.sockaddr_in(port, "127.0.0.1"), exception: false)
        end
      end
      error = failure(port: port, connection_timeout: 1)

      expect(chain_of(error)).to eq([Bunny::TCPConnectionFailedForAllHosts, Bunny::HostListDepleted,
                                     Bunny::TCPConnectionFailed, Bunny::ClientTimeout, Errno::ETIMEDOUT])
      expect(result_for(port: port, connection_timeout: 1)).to eq([false, { error_code: :timeout }])
    ensure
      fillers&.each(&:close)
      server&.close
    end

    it "reports a rejected password with no code even when an earlier host refused the connection" do
      # Reserve a port without listening so this does not depend on which loopback addresses the broker binds.
      Socket.open(:INET, :STREAM) do |socket|
        socket.bind(Socket.sockaddr_in(0, "127.0.0.1"))
        hosts = { hosts: ["127.0.0.1:#{socket.local_address.ip_port}", "127.0.0.1:#{port}"],
                  hosts_shuffle_strategy: ->(list) { list } }
        error = failure(pass: "wrong-#{SecureRandom.hex(4)}", **hosts)

        expect(chain_of(error)).to eq([Bunny::AuthenticationFailureError, Bunny::TCPConnectionFailed,
                                       Errno::ECONNREFUSED])
        expect(check.send(:error_code_for, error)).to be_nil
        expect(result_for(pass: "wrong-#{SecureRandom.hex(4)}", **hosts)).to eq([false, {}])
      end
    end
  end
end
