# frozen_string_literal: true

require "spec_helper"
require "rack/lint"
require "rack/mock"

describe "Rack response contract" do
  let(:app) { ->(_env) { [404, { "content-type" => "text/plain" }, ["Not found"]] } }
  let(:middleware) { Rack::Healthcheck::Middleware.new(app) }
  let(:request) { Rack::MockRequest.new(Rack::Lint.new(middleware)) }

  describe "/healthcheck" do
    let(:load_balancer) { Rack::Healthcheck::Actions::LoadBalancer }

    around do |example|
      original_status = load_balancer.status
      example.run
    ensure
      load_balancer.status = original_status
    end

    %w[GET POST DELETE].each do |method|
      it "returns a valid Rack response to #{method}" do
        load_balancer.status = method == "POST" ? load_balancer::DEAD : load_balancer::LIVE
        response = request.request(method, "/healthcheck")

        expect(response.status).to eq(200)
        expect(response["content-type"]).to eq("text/plain")
        expect(response.body).to eq(method == "DELETE" ? "DEAD" : "LIVE")
      end
    end
  end

  describe "/healthcheck/complete" do
    let(:configuration) { Rack::Healthcheck::Configuration.new }
    let(:auth) { { "HTTP_AUTHORIZATION" => "Basic #{['monitor:example-password'].pack('m0')}" } }

    def failing_check(optional:)
      options = {
        url: "https://user:fake-url-secret@example.test/health?key=fake-query-secret",
        service_type: "INTERNAL_SERVICE", expected_result: "LIVE", optional: optional
      }
      Rack::Healthcheck::Checks::HTTPRequest.new("service", options).tap do |check|
        allow(check).to receive(:http_get).and_raise(IOError, "unavailable: fake-exception-secret")
      end
    end

    before do
      allow(Rack::Healthcheck).to receive(:configuration).and_return(configuration)
      configuration.basic_auth = { username: "monitor", password: "example-password" }
    end

    it "returns a valid Rack response with an empty list when no checks are configured" do
      configuration.checks = nil
      response = request.get("/healthcheck/complete", auth)

      expect(response.status).to eq(200)
      expect(response["content-type"]).to eq("application/json")
      expect(JSON.parse(response.body)).to include("status" => true, "checks" => [])
    end

    it "reports a failing optional check without marking the endpoint unhealthy" do
      configuration.checks = [failing_check(optional: true)]

      response = request.get("/healthcheck/complete", auth)
      body = JSON.parse(response.body)

      expect(response.status).to eq(200)
      expect(body).to include("status" => true)
      expect(body.fetch("checks")).to contain_exactly(a_hash_including("name" => "service", "status" => false, "optional" => true))
    end

    it "fails on a required check, omitting URLs and error details without changing the check's own result" do
      check = failing_check(optional: false)
      configuration.checks = [check]

      response = request.get("/healthcheck/complete", auth)
      result = JSON.parse(response.body).fetch("checks").first

      expect(response.status).to eq(503)
      expect(response["content-type"]).to eq("application/json")
      expect(response["cache-control"]).to eq("no-store")

      expect(result).not_to have_key("url")
      expect(result).not_to have_key("details")
      expect(response.body).not_to include("fake-url-secret", "fake-query-secret", "fake-exception-secret", "example.test")
      expect(check.to_hash).to include(details: "unavailable: fake-exception-secret")
    end

    it "projects string-keyed custom results without exposing unrecognized output" do
      result = { "name" => "custom", "type" => "CACHE", "status" => true, "optional" => false, "time" => 0.0,
                 "details" => { "message" => "fake-secret" }, "debug" => "fake-secret" }
      configuration.checks = [double(run: nil, keep_in_pool?: true, to_hash: result)]

      response = request.get("/healthcheck/complete", auth)

      expect(JSON.parse(response.body).fetch("checks")).to eq([result.slice("name", "type", "status", "optional", "time")])
    end

    it "returns a generic non-cacheable error if a probe unexpectedly raises" do
      check = double
      allow(check).to receive(:run) do
        Thread.current.report_on_exception = false
        raise IOError, "fake-exception-secret"
      end
      configuration.checks = [check]

      response = request.get("/healthcheck/complete", auth)

      expect(response.status).to eq(500)
      expect(response["cache-control"]).to eq("no-store")
      expect(response.body).to eq("Internal Server Error")
    end

    it "does not turn a request timeout into a generic 500" do
      check = double
      allow(check).to receive(:run) do
        Thread.current.report_on_exception = false
        raise Timeout::Error, "fake-timeout"
      end
      configuration.checks = [check]

      expect { request.get("/healthcheck/complete", auth) }.to raise_error(Timeout::Error, "fake-timeout")
    end
  end
end
