# frozen_string_literal: true

require_relative "../support/http_smoke/run"

RSpec.describe "Middleware over HTTP" do
  # Build and unpack the gem once for all hosts.
  before(:context) do
    @package = HTTPSmoke::Runner.build_package
    @workspace = @package.tmp
    @library = @package.lib
  end

  after(:context) { HTTPSmoke::Runner.cleanup_package(@package) }

  HTTPSmoke::Runner::HOSTS.each do |host|
    it "serves application traffic and explicit health checks on #{host}" do
      HTTPSmoke::Runner.with_host(host, @workspace, @library) do |port|
        HTTPSmoke::HTTP.connect(port) do |http|
          expect(HTTPSmoke::HTTP.response(http.get("/"))).to eq(["200", "text/plain", "app"])
          missing = http.get("/missing")
          expect(missing.code).to eq("404")
          expect(missing.body).to eq("not found") if host == "rack" # the app's own fallback
          expect(HTTPSmoke::HTTP.response(http.get("/healthcheck"))).to eq(["200", "text/plain", "LIVE"])

          unauthorized = http.get("/healthcheck/complete")
          expect(unauthorized.code).to eq("401")
          expect(unauthorized["www-authenticate"]).to eq('Basic realm="Healthcheck"')
          expect(unauthorized["cache-control"]).to eq("no-store")

          credentials = ["fixture-monitor:fixture:password"].pack("m0")
          complete = http.get("/healthcheck/complete", "Authorization" => "Basic #{credentials}")
          expect([complete.code, complete.content_type]).to eq(["200", "application/json"])
          expect(complete["cache-control"]).to eq("no-store")
          expect(JSON.parse(complete.body)).to eq(
            "name" => "fixture", "version" => "1", "status" => true,
            "checks" => [{ "name" => "manual", "status" => true, "optional" => false }]
          )
        end
      end
    end
  end

  describe "with an explicit HTTP upstream check" do
    reply = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 10\r\nConnection: close\r\n\r\nraw-secret"

    HTTPSmoke::Runner::HOSTS.each do |host|
      it "reports the upstream status without its URL or body on #{host}" do
        HTTPSmoke::HTTP.with_upstream(reply) do |upstream|
          env = { "HEALTHCHECK_UPSTREAM_URL" => upstream }
          HTTPSmoke::Runner.with_host(host, @workspace, @library, extra_env: env) do |port|
            HTTPSmoke::HTTP.connect(port) do |http|
              credentials = ["fixture-monitor:fixture:password"].pack("m0")
              complete = http.get("/healthcheck/complete", "Authorization" => "Basic #{credentials}")

              expect(complete.code).to eq("200")
              expect(complete.body).not_to match(/raw-secret|raw-query|private-path|127\.0\.0\.1/)
              expect(JSON.parse(complete.body).fetch("checks").last.except("time")).to eq(
                "name" => "upstream", "type" => "EXTERNAL_SERVICE", "status" => false, "optional" => true,
                "http_status" => 503, "error_code" => "unexpected_status"
              )
            end
          end
        end
      end
    end
  end
end
