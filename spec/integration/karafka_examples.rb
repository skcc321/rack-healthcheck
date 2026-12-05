# frozen_string_literal: true

require "karafka"
require "rack/lint"
require "rack/mock"
require "rack/healthcheck"
require "rack/healthcheck/checks/karafka"
require "socket"

RSpec.describe "Karafka broker metadata against disposable Kafka" do
  let(:configuration) { Rack::Healthcheck::Configuration.new }
  let(:request) do
    app = ->(_env) { [200, { "content-type" => "text/plain" }, ["host"]] }
    Rack::MockRequest.new(Rack::Lint.new(Rack::Healthcheck::Middleware.new(app)))
  end

  before do
    allow(Rack::Healthcheck).to receive(:configuration).and_return(configuration)
    configuration.basic_auth = { credentials: "monitor:example" }
    Karafka::App.setup do |config|
      config.kafka = { "bootstrap.servers": ENV.fetch("KARAFKA_TEST_BOOTSTRAP"), log_level: 0 }
      config.internal.connection.proxy.metadata.timeout = 500
      config.internal.connection.proxy.metadata.max_attempts = 1
    end
  end

  def probe(admin)
    configuration.checks = [Rack::Healthcheck::Checks::Karafka.new("Kafka metadata") { admin }]
    response = request.get("/healthcheck/complete", "HTTP_AUTHORIZATION" => "Basic #{['monitor:example'].pack('m0')}")
    [response.status, JSON.parse(response.body).fetch("checks").first]
  end

  it "gets cluster metadata without a running consumer process" do
    expect(Karafka::App.running?).to be(false)
    status, row = probe(Karafka::Admin.new)
    expect(status).to eq(200)
    expect(row).to include("status" => true)
    expect(row.keys).to contain_exactly("name", "type", "status", "optional", "time")
    expect(Karafka::App.running?).to be(false)
  end

  it "returns a redacted failure when TCP accepts connections but does not speak Kafka" do
    TCPServer.open("127.0.0.1", 0) do |server|
      admin = Karafka::Admin.new(kafka: { "bootstrap.servers": "127.0.0.1:#{server.addr[1]}" })
      status, row = probe(admin)
      expect(status).to eq(503)
      expect(row).to include("status" => false)
      expect(row.keys).to contain_exactly("name", "type", "status", "optional", "time")
    end
  end
end
