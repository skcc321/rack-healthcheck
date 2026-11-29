# frozen_string_literal: true

require "rack/healthcheck"

# A deterministic, app-owned check exercising the stable configuration API.
class FixtureCheck
  def run
    @healthy = true
  end

  def keep_in_pool?
    @healthy
  end

  def to_hash
    { name: "manual", status: @healthy, optional: false }
  end

  # Present only for the opt-in HTTP smoke example; no network happens until /complete.
  def self.upstream_checks
    url = ENV.fetch("HEALTHCHECK_UPSTREAM_URL", nil)
    url ? [Rack::Healthcheck::Checks::HTTP.new("upstream", url: url, optional: true)] : []
  end

  def self.configure(basic_auth)
    Rack::Healthcheck.configure do |config|
      config.app_name = "fixture"
      config.app_version = "1"
      config.checks = [new, *upstream_checks]
      config.basic_auth = basic_auth
    end
  end
end
