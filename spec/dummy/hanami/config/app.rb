# frozen_string_literal: true

require_relative "../../manual_check"

FixtureCheck.configure(credentials: "fixture-monitor:fixture:password")

module Smoke
  class App < Hanami::App
    config.middleware.use Rack::Healthcheck::Middleware
  end
end
