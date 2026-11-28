# frozen_string_literal: true

require "spec_helper"
require "rack/lint"
require "rack/mock"
require "redis"
require "redis_client"

RSpec.describe "A client-backed Redis check" do
  let(:configuration) { Rack::Healthcheck::Configuration.new }
  let(:app) { ->(_env) { [200, { "content-type" => "text/plain" }, ["app"]] } }
  let(:request) { Rack::MockRequest.new(Rack::Lint.new(Rack::Healthcheck::Middleware.new(app))) }
  let(:pool) { RedisClient.config.new_pool(size: 1) }

  before do
    allow(Rack::Healthcheck).to receive(:configuration).and_return(configuration)
  end

  it "resolves only on the detailed route, probes once, and does not close the pool" do
    resolutions = []
    check = Rack::Healthcheck::Checks::RedisClient.new("cache") do
      resolutions << :resolved
      pool
    end
    configuration.checks = [check]
    expect(request.get("/").body).to eq("app")
    expect(request.get("/healthcheck").status).to eq(200)
    expect(resolutions).to be_empty
    expect(pool).to receive(:call_once).with("PING").once.and_return("PONG")
    expect(pool).not_to receive(:close)

    response = request.get("/healthcheck/complete")
    expect(response.status).to eq(200)
    expect(JSON.parse(response.body).fetch("checks")).to contain_exactly(
      a_hash_including("name" => "cache", "status" => true, "optional" => false)
    )
    expect(resolutions).to eq([:resolved])
  end

  [nil, []].each do |checks|
    it "keeps the report empty for legacy configuration #{checks.inspect}" do
      configuration.checks = checks unless checks.nil?
      response = request.get("/healthcheck/complete")
      expect(response.status).to eq(200)
      expect(JSON.parse(response.body)).to include("status" => true, "checks" => [])
    end
  end

  it "runs an existing check alongside an optional client-backed check" do
    legacy = Rack::Healthcheck::Checks::Redis.new("legacy", { url: "redis://localhost:6379" })
    allow(Redis).to receive(:new).and_return(double(info: {}, close: nil))
    optional = Rack::Healthcheck::Checks::RedisClient.new("cache", optional: true) { raise "secret resolver output" }
    configuration.checks = [legacy, optional]

    response = request.get("/healthcheck/complete")
    expect(response.status).to eq(200)
    expect(JSON.parse(response.body).fetch("checks")).to contain_exactly(
      a_hash_including("name" => "legacy", "status" => true, "optional" => false),
      a_hash_including("name" => "cache", "status" => false, "optional" => true, "details" => "Redis client resolution failed")
    )
    expect(response.body).not_to include("secret resolver output")
  end

  [nil, Object.new].each do |client|
    it "fails a required check when the resolver returns #{client.class}" do
      configuration.checks = [Rack::Healthcheck::Checks::RedisClient.new("sessions") { client }]
      response = request.get("/healthcheck/complete")
      expect(response.status).to eq(503)
      expect(JSON.parse(response.body).fetch("checks").first).to include("status" => false, "details" => "Redis client resolution failed")
    end
  end

  it "reports a failed probe without leaking the exception and clears failure on recovery" do
    client = RedisClient.config.new_client
    configuration.checks = [Rack::Healthcheck::Checks::RedisClient.new("sessions") { client }]
    allow(client).to receive(:call_once).with("PING").and_raise(IOError, "secret probe output")
    failed = request.get("/healthcheck/complete")
    expect(failed.status).to eq(503)
    expect(failed.body).not_to include("secret probe output")
    expect(JSON.parse(failed.body).fetch("checks").first).to include("status" => false, "details" => "Redis PING failed")

    allow(client).to receive(:call_once).with("PING").and_return("PONG")
    recovered = request.get("/healthcheck/complete")
    expect(recovered.status).to eq(200)
    expect(JSON.parse(recovered.body).fetch("checks").first).not_to have_key("details")
  end
end
