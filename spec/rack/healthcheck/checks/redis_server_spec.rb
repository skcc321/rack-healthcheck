# frozen_string_literal: true

require "spec_helper"
require "redis"
require "securerandom"

# Runs the Redis check against a real, password-protected Redis server. CI starts one (see .github/workflows/ci.yml);
# locally start the one in spec/compose.yaml and set REDIS_TEST_URL and REDIS_TEST_PASSWORD, for example
#   docker compose -f spec/compose.yaml up --detach --wait
#   REDIS_TEST_URL=redis://127.0.0.1:6379 REDIS_TEST_PASSWORD=healthcheck-dev bundle exec rspec
# The examples use CLIENT PAUSE and ACL SETUSER, so they need a server of their own. In CI they never skip silently.
describe Rack::Healthcheck::Checks::Redis, "against a real server" do
  if ENV["REDIS_TEST_URL"].to_s.empty? || ENV["REDIS_TEST_PASSWORD"].to_s.empty?
    it "needs REDIS_TEST_URL and REDIS_TEST_PASSWORD" do
      raise "REDIS_TEST_URL and REDIS_TEST_PASSWORD must be set in CI" if ENV["CI"]

      skip "set REDIS_TEST_URL and REDIS_TEST_PASSWORD to run the real-server examples"
    end
  else
    let(:base_url) { ENV.fetch("REDIS_TEST_URL") }
    let(:password) { ENV.fetch("REDIS_TEST_PASSWORD") }
    let(:admin) { Redis.new(url: base_url, password: password, timeout: 5) }
    let(:check) { described_class.new("name", { url: base_url, password: password }) }

    after { admin.close }

    def client(**)
      Redis.new(url: base_url, timeout: 5, reconnect_attempts: 0, **)
    end

    # What the real server makes redis-rb raise, so the mapping is tested against real exception chains.
    def failure
      yield
      raise "the server did not fail"
    rescue Redis::BaseError => e
      e
    end

    def chain_of(error)
      chain = []
      while error
        chain << error.class
        error = error.cause
      end
      chain
    end

    def result_for(**options)
      probe = described_class.new("name", { url: base_url, timeout: 5, reconnect_attempts: 0 }.merge(options))
      probe.run
      [probe.status, probe.public_diagnostics]
    end

    def with_user(rules)
      user = "healthcheck-#{SecureRandom.hex(4)}"
      user_password = SecureRandom.hex(8)
      admin.call("ACL", "SETUSER", user, "on", ">#{user_password}", "~*", "+@all", *rules)
      yield user, user_password
    ensure
      admin.call("ACL", "DELUSER", user) if user
    end

    it "is healthy with the right password and publishes no code" do
      expect(result_for(password: password)).to eq([true, {}])
    end

    it "treats a rejected password as an authentication failure that redis-rb reports as a connection error" do
      error = failure { client(password: "wrong-#{SecureRandom.hex(4)}").info }

      expect(chain_of(error)).to eq([Redis::CannotConnectError, RedisClient::AuthenticationError])
      expect(check.send(:error_code_for, error)).to be_nil
      expect(result_for(password: "wrong-#{SecureRandom.hex(4)}")).to eq([false, {}])
    end

    it "reports a missing password (NOAUTH) with no code" do
      error = failure { client.info }

      expect(chain_of(error)).to eq([Redis::CommandError, RedisClient::CommandError])
      expect(check.send(:error_code_for, error)).to be_nil
      expect(result_for).to eq([false, {}])
    end

    it "reports a user that may not run INFO (NOPERM) with no code, and the same user is healthy with INFO" do
      with_user(["-info"]) do |user, user_password|
        error = failure { client(username: user, password: user_password).info }

        expect(chain_of(error)).to eq([Redis::PermissionError, RedisClient::PermissionError])
        expect(check.send(:error_code_for, error)).to be_nil
        expect(result_for(username: user, password: user_password)).to eq([false, {}])
      end

      with_user(["+info"]) do |user, user_password|
        expect(result_for(username: user, password: user_password)).to eq([true, {}])
      end
    end

    it "reports a server that stops answering while connecting as timeout" do
      admin.call("CLIENT", "PAUSE", "1500", "ALL")

      expect(result_for(password: password, timeout: 0.3)).to eq([false, { error_code: :timeout }])
    ensure
      admin.call("PING") # blocks until the pause has ended, so later examples see a responsive server
    end

    it "maps a stall after authentication to timeout" do
      connected = client(password: password, timeout: 0.3)
      connected.ping
      admin.call("CLIENT", "PAUSE", "1500", "ALL")
      error = failure { connected.info }

      expect(chain_of(error)).to eq([Redis::TimeoutError, RedisClient::ReadTimeoutError])
      expect(check.send(:error_code_for, error)).to eq(:timeout)
    ensure
      connected&.close
      admin.call("PING")
    end

    it "maps a connection killed by the server to connection_error" do
      connected = client(password: password)
      connected.ping
      admin.call("CLIENT", "KILL", "ID", connected.call("CLIENT", "ID").to_s)
      error = failure { connected.info }

      expect(check.send(:error_code_for, error)).to eq(:connection_error)
    ensure
      connected&.close
    end
  end
end
