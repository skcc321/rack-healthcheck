# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "simplecov"
require "pry"
require "timecop"

SimpleCov.start do
  skip "/spec"
end

require "rack/healthcheck"

require_relative "support/error_code_hook_examples"
require_relative "support/error_chains"
require_relative "support/postgres_server"

RSpec.configure do |config|
  config.example_status_persistence_file_path = "rspec/status.txt"

  config.mock_with :rspec do |mocks|
    # mocks.verify_doubled_constant_names = true
    # mocks.verify_partial_doubles = true
  end
end
