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
                 "details" => { "message" => "fake-secret" }, "debug" => "fake-secret",
                 http_status: 200, "http_status" => "fake-secret", error_code: "fake-secret", "error_code" => "fake-secret" }
      configuration.checks = [double(run: nil, keep_in_pool?: true, to_hash: result)]

      response = request.get("/healthcheck/complete", auth)

      expect(JSON.parse(response.body).fetch("checks")).to eq([result.slice("name", "type", "status", "optional", "time")])
    end

    { false => 503, true => 200 }.each do |optional, aggregate|
      it "projects a failed #{optional ? 'optional' : 'required'} HTTP check alongside a legacy check" do
        probe = Rack::Healthcheck::Checks::HTTP.new("upstream", optional: optional) { [429, "private-body"] }
        legacy = double(run: nil, keep_in_pool?: true, to_hash: { name: "legacy", status: true, http_status: "private-legacy" })
        configuration.checks = [legacy, probe]

        response = request.get("/healthcheck/complete", auth)
        body = JSON.parse(response.body)
        expect(response.status).to eq(aggregate)
        expect(body.fetch("status")).to eq(optional)
        checks = body.fetch("checks").map { |entry| entry.except("time") }
        upstream = { "name" => "upstream", "type" => "EXTERNAL_SERVICE", "status" => false, "optional" => optional,
                     "http_status" => 429, "error_code" => "unexpected_status" }
        expect(checks).to eq([{ "name" => "legacy", "status" => true }, upstream])
      end
    end

    it "does not let a spoofed type test or an overridden http_result add output" do
      spoof = double(run: nil, keep_in_pool?: true, to_hash: { name: "spoof", status: true },
                     is_a?: true, http_result: { http_status: 200, url: "fake-secret" })
      subclass = Class.new(Rack::Healthcheck::Checks::HTTP) do
        def http_result = { http_status: 999, error_code: "fake-secret", url: "fake-secret", details: "fake-secret" }
      end
      configuration.checks = [spoof, subclass.new("sub") { [200, nil] }]

      checks = JSON.parse(request.get("/healthcheck/complete", auth).body).fetch("checks")

      expect(checks.first).to eq("name" => "spoof", "status" => true)
      expect(checks.last).to include("name" => "sub").and(satisfy { |entry| (entry.keys - %w[name type status optional time]).empty? })
    end

    it "does not invoke the request callable until authenticated diagnostics run" do
      calls = Queue.new
      configuration.checks = [Rack::Healthcheck::Checks::HTTP.new("upstream") do
        calls << true
        raise IOError, "private-exception"
      end]

      expect(request.get("/healthcheck").status).to eq(200)
      expect(request.get("/healthcheck/complete").status).to eq(401)
      expect(calls).to be_empty

      response = request.get("/healthcheck/complete", auth)
      expect(calls.size).to eq(1)
      expect(response.status).to eq(503)
      expect(JSON.parse(response.body).fetch("checks").first.except("time")).to eq(
        "name" => "upstream", "type" => "EXTERNAL_SERVICE", "status" => false, "optional" => false, "error_code" => "transport_error"
      )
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

    it "returns a generic error when a check times out" do
      check = double
      allow(check).to receive(:run) do
        Thread.current.report_on_exception = false
        raise Net::ReadTimeout, "private probe context"
      end
      configuration.checks = [check]

      response = request.get("/healthcheck/complete", auth)

      expect([response.status, response["content-type"], response["cache-control"], response.body])
        .to eq([500, "text/plain", "no-store", "Internal Server Error"])
    end

    it "lets a real probe-local timeout fire without preventing a later request" do
      stub_const("Rack::Healthcheck::DiagnosticReporter::DIAGNOSTIC_WAIT", 5)
      attempts = Queue.new
      attempts << :timeout << :recover
      blocked = Queue.new
      timed_out = Queue.new
      check = double(keep_in_pool?: true, to_hash: { name: "service", status: true })
      allow(check).to receive(:run) do
        Thread.current.report_on_exception = false
        if attempts.pop(true) == :timeout
          # The fallback bounds the regression on a worker that masks the timeout.
          Timeout.timeout(0.05) { blocked.pop(timeout: 1) }
        end
      rescue Timeout::Error
        timed_out << true
        raise
      end
      configuration.checks = [check]

      errors = StringIO.new
      response = request.get("/healthcheck/complete", auth.merge("rack.errors" => errors))

      expect([response.status, response["content-type"], response["cache-control"], response.body])
        .to eq([500, "text/plain", "no-store", "Internal Server Error"])
      expect(timed_out.size).to eq(1)
      expect(errors.string).to eq("rack-healthcheck failure=worker_timeout check=1\n")

      recovered = request.get("/healthcheck/complete", auth)
      expect(recovered.status).to eq(200)
      expect(JSON.parse(recovered.body)).to include("status" => true, "checks" => [{ "name" => "service", "status" => true }])
    end

    it "propagates a deadline raised in the HTTP request thread" do
      started = Queue.new
      release = Queue.new
      check = double
      allow(check).to receive(:run) do
        started << true
        raise "test gate timed out" unless release.pop(timeout: 5)
      end
      configuration.checks = [check]
      client = request
      credentials = auth
      thread = Thread.new do
        Thread.current.report_on_exception = false
        client.get("/healthcheck/complete", credentials)
      end

      expect(started.pop(timeout: 5)).to be(true)
      thread.raise(Timeout::Error, "request deadline")
      release << true
      expect { thread.value }.to raise_error(Timeout::Error, "request deadline")
    ensure
      release << true
      begin
        thread&.join(5)
      rescue Timeout::Error
        # The request deadline is asserted above.
      end
    end
  end
end
