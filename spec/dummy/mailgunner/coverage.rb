# frozen_string_literal: true

require "simplecov"

SimpleCov.start do
  cover "lib/rack/healthcheck/checks/mailgunner.rb"
  coverage_dir "coverage/mailgunner"
  formats :json
end
