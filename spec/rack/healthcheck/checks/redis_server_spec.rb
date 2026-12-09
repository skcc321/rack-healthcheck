# frozen_string_literal: true

require "spec_helper"
require "connection_pool"
require "rack/mock"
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

    it "borrows a connected Redis client without closing its connection" do
      shared = client(password: password)
      id = shared.call("CLIENT", "ID")
      probe = described_class.new("cache", { client: shared })

      probe.run

      expect([probe.status, probe.public_diagnostics]).to eq([true, {}])
      expect(shared.call("CLIENT", "ID")).to eq(id)
    ensure
      shared&.close
    end

    it "borrows a Redis client from an application-owned pool" do
      pool = ConnectionPool.new(size: 1, timeout: 0.2) { client(password: password) }
      id = pool.with { |redis| redis.call("CLIENT", "ID") }
      probe = described_class.new("cache", { pool: pool })

      probe.run

      expect([probe.status, probe.public_diagnostics]).to eq([true, {}])
      expect(Thread.new { pool.with { |redis| redis.call("CLIENT", "ID") } }.value).to eq(id)
    ensure
      pool&.shutdown(&:close)
    end

    %i[client pool].each do |source|
      it "rejects a pool wrapper passed as #{source} without borrowing from it" do
        allocated = []
        wrapper = ConnectionPool::Wrapper.new(size: 1, timeout: 0.2) do
          client(password: password).tap { |redis| allocated << redis }
        end
        probe = described_class.new("cache", { source => wrapper })

        probe.run

        expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
        expect(allocated).to be_empty
      ensure
        wrapper&.pool_shutdown(&:close)
      end
    end

    it "rejects a raw RedisClient" do
      raw = RedisClient.config(url: base_url, password: password, timeout: 1).new_client
      probe = described_class.new("cache", { client: raw })

      probe.run

      expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
    ensure
      raw&.close
    end

    it "rejects a pool of raw RedisClient connections without keeping the lease" do
      raw = RedisClient.config(url: base_url, password: password, timeout: 1).new_client
      pool = ConnectionPool.new(size: 1, timeout: 0.2) { raw }
      probe = described_class.new("cache", { pool: pool })

      probe.run

      expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
      expect(Thread.new { pool.with { |connection| connection } }.value).to equal(raw)
    ensure
      pool&.shutdown(&:close)
    end

    %i[client pool].each do |source|
      it "rejects an explicitly nil #{source}" do
        probe = described_class.new("cache", { source => nil })

        probe.run

        expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
      end
    end

    it "reports a timeout from the borrowed client's own deadline" do
      shared = client(password: password, timeout: 0.3)
      shared.ping
      probe = described_class.new("cache", { client: shared })
      admin.call("CLIENT", "PAUSE", "1500", "ALL")

      probe.run

      expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :timeout }])
      admin.ping # wait for the pause to end before exercising the app's client again
      expect(shared.ping).to eq("PONG")
    ensure
      admin.ping
      shared&.close
    end

    it "returns a lease after INFO is denied without closing the borrowed connection" do
      with_user(["-info"]) do |user, user_password|
        pool = ConnectionPool.new(size: 1, timeout: 0.2) { client(username: user, password: user_password) }
        id = pool.with { |redis| redis.call("CLIENT", "ID") }
        probe = described_class.new("cache", { pool: pool })

        probe.run

        expect([probe.status, probe.public_diagnostics]).to eq([false, {}])
        # Another thread cannot re-enter the original checkout if it was leaked.
        expect(Thread.new { pool.with { |redis| redis.call("CLIENT", "ID") } }.value).to eq(id)
      ensure
        pool&.shutdown(&:close)
      end
    end

    it "reports pool exhaustion as timeout even when Redis is reachable" do
      pool = ConnectionPool.new(size: 1, timeout: 0.05) { client(password: password) }
      probe = described_class.new("cache", { pool: pool })

      pool.with do |redis|
        expect(redis.ping).to eq("PONG")
        worker = Thread.new { probe.run }
        expect(worker.join(5)).not_to be_nil
        expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :timeout }])
      end
    ensure
      pool&.shutdown(&:close)
    end

    it "keeps parallel probes and application commands on the same client from mixing replies" do
      shared = client(password: password)
      id = shared.call("CLIENT", "ID")
      start = Queue.new
      workers = Array.new(8) do |i|
        Thread.new do
          start.pop
          probe = described_class.new("cache", { client: shared })
          Array.new(40) do |j|
            token = "echo-#{i}-#{j}"
            probe.run
            [probe.status, shared.echo(token) == token]
          end
        end
      end

      workers.size.times { start << true }
      expect(workers.flat_map(&:value)).to all(eq([true, true]))
      expect(shared.call("CLIENT", "ID")).to eq(id)
    ensure
      workers&.each(&:join)
      shared&.close
    end

    it "keeps borrowed Redis client configuration and errors out of the detailed endpoint" do
      rejected = "wrong-#{SecureRandom.hex(4)}"
      shared = client(password: rejected)
      configuration = Rack::Healthcheck::Configuration.new
      configuration.basic_auth = { credentials: "monitor:fixture-monitor" }
      probe = described_class.new("cache", { client: shared })
      configuration.checks = [probe]
      allow(Rack::Healthcheck).to receive(:configuration).and_return(configuration)
      app = Rack::Healthcheck::Middleware.new(->(_env) { [404, {}, []] })
      basic = ["monitor:fixture-monitor"].pack("m0")

      report = Rack::MockRequest.new(app).get("/healthcheck/complete", "HTTP_AUTHORIZATION" => "Basic #{basic}")

      expect(report.status).to eq(503)
      expect(probe.details).to include("WRONGPASS")
      result = JSON.parse(report.body).fetch("checks").first
      expect(result.keys).to contain_exactly("name", "type", "status", "optional", "time")
      expect(result).to include("status" => false)
      expect(report.body).not_to include(rejected, "WRONGPASS", "127.0.0.1")
    ensure
      shared&.close
    end

    [%i[client url], %i[client timeout], %i[pool password], %i[client pool]].each do |first, second|
      it "rejects combining #{first} and #{second}" do
        shared = client(password: password)
        pool = ConnectionPool.new(size: 1, timeout: 0.2) { client(password: password) }
        selections = { client: shared, pool: pool, url: base_url, timeout: 1, password: password }
        probe = described_class.new("cache", { first => selections.fetch(first), second => selections.fetch(second) })

        probe.run

        expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
      ensure
        pool&.shutdown(&:close)
        shared&.close
      end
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
