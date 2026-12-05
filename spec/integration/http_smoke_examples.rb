# frozen_string_literal: true

require_relative "../support/http_smoke/run"
require "rack/healthcheck"

RSpec.describe "Middleware over HTTP" do
  # Build and unpack the gem once for all hosts.
  before(:context) do
    @package = HTTPSmoke::Runner.build_package
    @workspace = @package.tmp
    @library = @package.lib
  end

  after(:context) { HTTPSmoke::Runner.cleanup_package(@package) }

  describe "Action Cable on Rails with the async adapter" do
    it "requires an accepted Action Cable connection, not just a successful upgrade" do
      env = { "HEALTHCHECK_SMOKE_HIJACK_PATH" => "/cable" }
      Dir.mktmpdir("cable-", @workspace) do |dir|
        HTTPSmoke::Runner.with_host("rails", dir, @library, extra_env: env) { |port| expect_cable_results(port) }
      end
    end

    def expect_cable_results(port)
      origin = "http://probe.example.test"
      url = "ws://127.0.0.1:#{port}/cable"

      expect(result_of_cable(url, origin)).to eq([true, {}])
      expect(result_of_cable("#{url}?deny=1", origin)).to eq([false, {}])
      expect(result_of_cable(url, "http://wrong.example.test")).to eq([false, {}])
      expect(result_of_cable("ws://127.0.0.1:#{port}/", origin)).to eq([false, {}])
    end

    def result_of_cable(url, origin)
      check = Rack::Healthcheck::Checks::ActionCable.new("Cable", { url: url, origin: origin })
      check.run
      [check.status, check.public_diagnostics]
    end
  end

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
end
