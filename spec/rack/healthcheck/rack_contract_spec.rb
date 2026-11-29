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

    def http_request_check(optional:)
      options = {
        url: "https://user:fake-url-secret@example.test/health?key=fake-query-secret",
        service_type: "INTERNAL_SERVICE", expected_result: "LIVE", optional: optional
      }
      Rack::Healthcheck::Checks::HTTPRequest.new("service", options)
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
      configuration.checks = [http_request_check(optional: true)]
      allow(Net::HTTP).to receive(:start).and_raise(IOError, "unavailable: fake-exception-secret")

      response = request.get("/healthcheck/complete", auth)
      body = JSON.parse(response.body)

      expect(response.status).to eq(200)
      expect(body).to include("status" => true)
      expect(body.fetch("checks")).to contain_exactly(a_hash_including("name" => "service", "status" => false, "optional" => true))
    end

    it "fails on a required check, omitting URLs and error details without changing the check's own result" do
      check = http_request_check(optional: false)
      configuration.checks = [check]
      allow(Net::HTTP).to receive(:start).and_raise(IOError, "unavailable: fake-exception-secret")

      response = request.get("/healthcheck/complete", auth)
      result = JSON.parse(response.body).fetch("checks").first

      expect(response.status).to eq(503)
      expect(response["content-type"]).to eq("application/json")
      expect(response["cache-control"]).to eq("no-store")

      expect(result).not_to have_key("url")
      expect(result).not_to have_key("details")
      expect(result).not_to have_key("http_status")
      expect(result.fetch("error_code")).to eq("connection_error")
      expect(response.body).not_to include("fake-url-secret", "fake-query-secret", "fake-exception-secret", "example.test")
      expect(check.to_hash).to include(details: "unavailable: fake-exception-secret")
    end

    [false, true].each do |optional|
      it "reports an upstream 418 without changing aggregation (optional: #{optional})" do
        configuration.checks = [http_request_check(optional: optional)]
        upstream = Net::HTTPClientError.new("1.1", "418", "private-reason-phrase")
        upstream["x-private"] = "private-header"
        allow(Net::HTTP).to receive(:start).and_return(upstream)

        response = request.get("/healthcheck/complete", auth)
        body = JSON.parse(response.body)

        expect(response.status).to eq(optional ? 200 : 503)
        expect(body.fetch("status")).to be(optional)
        entry = body.fetch("checks").first
        expect(entry).to include("status" => false, "optional" => optional)
        expect(entry.fetch("http_status")).to eql(418)
        expect(entry.keys).to contain_exactly(*%w[name type status optional time http_status])
        expect(response.body).not_to include("private-reason-phrase", "private-header", "example.test")
      end
    end

    it "replaces a previous upstream status with a timeout reason and clears the reason after recovery" do
      configuration.checks = [http_request_check(optional: false)]
      upstream = Net::HTTPOK.new("1.1", "200", "OK")
      allow(upstream).to receive(:body).and_return("LIVE")
      allow(Net::HTTP).to receive(:start).and_return(upstream)
      expect(JSON.parse(request.get("/healthcheck/complete", auth).body).fetch("checks").first).to include("http_status" => 200)

      allow(Net::HTTP).to receive(:start).and_raise(Net::ReadTimeout, "private-timeout-context")
      failed = request.get("/healthcheck/complete", auth)
      entry = JSON.parse(failed.body).fetch("checks").first
      expect(failed.status).to eq(503)
      expect(entry.fetch("error_code")).to eq("timeout")
      expect(entry).not_to have_key("http_status")
      expect(failed.body).not_to include("private-timeout-context")

      allow(Net::HTTP).to receive(:start).and_return(upstream)
      recovered = request.get("/healthcheck/complete", auth)
      expect(recovered.status).to eq(200)
      expect(JSON.parse(recovered.body).fetch("checks").first.keys).to contain_exactly(*%w[name type status optional time http_status])
    end

    describe "diagnostics offered by a check" do
      def report_for(offered)
        custom = double(run: nil, keep_in_pool?: true, to_hash: { name: "custom", type: "CACHE", status: true, optional: false, time: 0.0 },
                        public_diagnostics: offered)
        configuration.checks = [custom]
        response = request.get("/healthcheck/complete", auth)
        [response, JSON.parse(response.body).fetch("checks").first]
      end

      it "publishes valid values and drops other keys" do
        response, entry = report_for({ http_status: 204, url: "http://fake-secret", details: "fake-secret" })

        expect(entry.keys).to contain_exactly(*%w[name type status optional time http_status])
        expect(response.body).not_to include("fake-secret")
      end

      it "publishes a valid error code" do
        _, entry = report_for({ error_code: :connection_error })

        expect(entry.fetch("error_code")).to eq("connection_error")
      end

      Rack::Healthcheck::Checks::ErrorCode::CODES.each do |code|
        it "publishes the vocabulary code #{code}" do
          _, entry = report_for({ error_code: code })

          expect(entry.fetch("error_code")).to eq(code.to_s)
        end
      end

      %i[auth_error dns_error tls_error].each do |code|
        it "never publishes #{code}" do
          _, entry = report_for({ error_code: code })

          expect(entry.keys).to contain_exactly(*%w[name type status optional time])
        end
      end

      [100, 599].each do |status|
        it "publishes the boundary http_status #{status}" do
          _, entry = report_for({ http_status: status })

          expect(entry.fetch("http_status")).to eql(status)
        end
      end

      it "publishes a valid error code when the status is invalid" do
        _, entry = report_for({ http_status: 700, error_code: :timeout })

        expect(entry).to include("error_code" => "timeout")
        expect(entry).not_to have_key("http_status")
      end

      it "ignores a string-keyed error_code" do
        _, entry = report_for({ "error_code" => :timeout })

        expect(entry.keys).to contain_exactly(*%w[name type status optional time])
      end

      it "keeps the report when a check's hook raises" do
        custom = double(run: nil, keep_in_pool?: true, to_hash: { name: "custom", type: "CACHE", status: true, optional: false, time: 0.0 })
        allow(custom).to receive(:public_diagnostics).and_raise(RuntimeError, "fake-secret")
        configuration.checks = [custom]

        response = request.get("/healthcheck/complete", auth)

        expect(response.status).to eq(200)
        expect(JSON.parse(response.body).fetch("checks").first.keys).to contain_exactly(*%w[name type status optional time])
        expect(response.body).not_to include("fake-secret")
      end

      it "publishes the value it validated even if the hash changes between reads" do
        offered = Class.new(Hash) do
          def [](key)
            return unless key == :http_status

            @reads = (@reads || 0) + 1
            @reads == 1 ? 204 : "fake-secret"
          end
        end.new
        response, entry = report_for(offered)

        expect(entry.fetch("http_status")).to eql(204)
        expect(response.body).not_to include("fake-secret")
      end

      it "does not trust an object that claims to be an Integer" do
        liar = Object.new
        def liar.is_a?(_klass) = true
        def liar.coerce(other) = [other, 150]
        def liar.<=>(_other) = 0
        def liar.to_json(*) = '"fake-secret"'
        _, entry = report_for({ http_status: liar })

        expect(entry.keys).to contain_exactly(*%w[name type status optional time])
      end

      it "never publishes both fields" do
        _, entry = report_for({ http_status: 503, error_code: :timeout })

        expect(entry).to include("http_status" => 503)
        expect(entry).not_to have_key("error_code")
      end

      [99, 600, "200", 200.0, nil, { password: "fake-secret" }, Float::NAN].each do |value|
        it "drops http_status #{value.inspect}" do
          response, entry = report_for({ http_status: value })

          expect(entry.keys).to contain_exactly(*%w[name type status optional time])
          expect(response.status).to eq(200)
        end
      end

      ["fake-secret", :fake_secret, nil, 504, "timeout"].each do |value|
        it "drops error_code #{value.inspect}" do
          response, entry = report_for({ error_code: value })

          expect(entry.keys).to contain_exactly(*%w[name type status optional time])
          expect(response.body).not_to include("fake-secret", "fake_secret")
        end
      end

      ["http_status", [[:http_status, 200]], nil, "fake-secret"].each do |offered|
        it "ignores non-hash or string-keyed diagnostics #{offered.inspect}" do
          offered = { "http_status" => 200 } if offered == "http_status"
          _, entry = report_for(offered)

          expect(entry.keys).to contain_exactly(*%w[name type status optional time])
        end
      end
    end

    it "projects string-keyed custom results without exposing unrecognized output" do
      result = { "name" => "custom", "type" => "CACHE", "status" => true, "optional" => false, "time" => 0.0,
                 "details" => { "message" => "fake-secret" }, "debug" => "fake-secret",
                 "http_status" => 201, "error_code" => "timeout", http_status: 201, error_code: "timeout" }
      custom = double(run: nil, keep_in_pool?: true, to_hash: result)
      configuration.checks = [custom]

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
