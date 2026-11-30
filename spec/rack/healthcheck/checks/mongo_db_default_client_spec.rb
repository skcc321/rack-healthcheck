# frozen_string_literal: true

require "spec_helper"
require "mongoid"
require "socket"

# The :name option is documented as optional, so a check without it must use Mongoid's :default client.
# Runs against a real MongoDB with the same variables as the other real-server specs:
#   MONGO_TEST_USER=healthcheck MONGO_TEST_PASSWORD=healthcheck-dev [MONGO_TEST_PORT=27017] bundle exec rspec
describe Rack::Healthcheck::Checks::MongoDB, "with the default client" do
  if ENV["MONGO_TEST_USER"].to_s.empty? || ENV["MONGO_TEST_PASSWORD"].to_s.empty?
    it "needs MONGO_TEST_USER and MONGO_TEST_PASSWORD" do
      raise "MONGO_TEST_USER and MONGO_TEST_PASSWORD must be set in CI" if ENV["CI"]

      skip "set MONGO_TEST_USER and MONGO_TEST_PASSWORD to run the real-server examples"
    end
  else
    let(:port) { Integer(ENV.fetch("MONGO_TEST_PORT", "27017")) }
    let(:other_port) { TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] } }

    def client_config(port)
      { hosts: ["127.0.0.1:#{port}"], database: "healthcheck_test",
        options: { user: ENV.fetch("MONGO_TEST_USER"), password: ENV.fetch("MONGO_TEST_PASSWORD"),
                   auth_source: "admin", server_selection_timeout: 2, connect_timeout: 2, socket_timeout: 2 } }
    end

    around do |example|
      saved = Mongoid::Config.clients.dup
      Mongoid::Clients.clients.each_value(&:close)
      Mongoid::Clients.clients.clear
      example.run
    ensure
      Mongoid::Config.clients.replace(saved)
      Mongoid::Clients.clients.each_value(&:close)
      Mongoid::Clients.clients.clear
    end

    def run_check(config = {})
      check = described_class.new("name", config)
      check.run
      check.status
    end

    it "is healthy without a name when the :default client reaches the server" do
      Mongoid::Config.clients[:default] = client_config(port)

      expect(run_check).to be(true)
    end

    it "is healthy with an explicit nil name" do
      Mongoid::Config.clients[:default] = client_config(port)

      expect(run_check(name: nil)).to be(true)
    end

    it "uses the :default client, not another one, when no name is given" do
      Mongoid::Config.clients[:default] = client_config(other_port) # nothing listens here
      Mongoid::Config.clients[:healthy] = client_config(port)

      expect(run_check).to be(false)
      expect(run_check(name: :healthy)).to be(true)
    end

    it "still uses the named client when a name is given" do
      Mongoid::Config.clients[:default] = client_config(other_port)
      Mongoid::Config.clients[:analytics] = client_config(port)

      expect(run_check(name: :analytics)).to be(true)
    end

    it "is unhealthy, not raising, when no :default client is configured" do
      Mongoid::Config.clients.delete(:default)
      check = described_class.new("name")
      check.run

      expect(check.status).to be(false)
      expect(check.public_diagnostics).to eq({ error_code: :misconfigured })
    end
  end
end
