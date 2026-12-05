# frozen_string_literal: true

require "rails"
require "action_controller/railtie"
require "action_cable/engine"
require_relative "../../manual_check"

FixtureCheck.configure(credentials: "fixture-monitor:fixture:password")

class RailsSmoke < Rails::Application
  config.root = File.expand_path("..", __dir__)
  config.eager_load = false
  config.secret_key_base = SecureRandom.hex(32)
  config.logger = Logger.new(IO::NULL)
  config.hosts.clear
  config.action_cable.allowed_request_origins = ["http://probe.example.test"]
  config.middleware.use Rack::Healthcheck::Middleware
end

module ApplicationCable
  class Connection < ActionCable::Connection::Base
    def connect
      reject_unauthorized_connection if request.params["deny"] == "1"
      raise "expected the async fixture adapter" unless server.pubsub.instance_of?(ActionCable::SubscriptionAdapter::Async)
    end
  end
end
