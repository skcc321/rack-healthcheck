# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/checks/karafka"
require "rack/mock"
require "rack/lint"

describe Rack::Healthcheck::Checks::Karafka do
  let(:admin) { double("Karafka admin", cluster_info: metadata) }
  let(:metadata) { Struct.new(:brokers).new([{ id: 1 }]) }
  let(:optional) { false }
  let(:check) { described_class.new("Kafka metadata", optional: optional) { admin } }
  let(:configuration) { Rack::Healthcheck::Configuration.new }
  let(:request) do
    app = ->(_env) { [200, { "content-type" => "text/plain" }, ["host"]] }
    Rack::MockRequest.new(Rack::Lint.new(Rack::Healthcheck::Middleware.new(app)))
  end

  before do
    allow(Rack::Healthcheck).to receive(:configuration).and_return(configuration)
    configuration.basic_auth = { credentials: "monitor:example" }
    configuration.checks = [check]
  end

  def detailed
    request.get("/healthcheck/complete", "HTTP_AUTHORIZATION" => "Basic #{['monitor:example'].pack('m0')}")
  end

  it "rejects a missing admin resolver" do
    expect { described_class.new("Kafka metadata") }.to raise_error(ArgumentError, /admin resolver/)
  end

  it "only resolves the admin for an authenticated detailed request" do
    resolver = spy("admin resolver", call: admin)
    configuration.checks = [described_class.new("Kafka metadata", &resolver.method(:call))]

    expect(request.get("/").status).to eq(200)
    expect(request.get("/healthcheck").status).to eq(200)
    expect(request.get("/healthcheck/complete").status).to eq(401)
    expect(resolver).not_to have_received(:call)
    expect(detailed.status).to eq(200)
    expect(resolver).to have_received(:call).once
    expect(admin).to have_received(:cluster_info).once
  end

  it "fails when cluster metadata contains no brokers" do
    metadata.brokers.clear

    expect(detailed.status).to eq(503)
    expect(check.status).to be(false)
  end

  it "keeps driver failure details and ambiguous codes out of the public response" do
    allow(admin).to receive(:cluster_info).and_raise(Errno::ECONNREFUSED, "private broker address")

    response = detailed
    expect(response.status).to eq(503)
    row = JSON.parse(response.body).fetch("checks").first
    expect(row).to include("status" => false, "optional" => false, "type" => "MESSAGING")
    expect(row.keys).to contain_exactly("name", "type", "status", "optional", "time")
    expect(response.body).not_to include("private broker address")
  end

  context "with an optional probe" do
    let(:optional) { true }
    let(:admin) { nil }

    it "fails the row without failing the report if the resolver returns no admin" do
      response = detailed
      expect(response.status).to eq(200)
      expect(JSON.parse(response.body).fetch("checks").first).to include("status" => false, "optional" => true)
    end
  end
end
