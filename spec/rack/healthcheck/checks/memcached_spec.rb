# frozen_string_literal: true

require "spec_helper"
require "rack/lint"
require "rack/mock"

RSpec.describe "Memcached Rack check" do
  let(:configuration) { Rack::Healthcheck::Configuration.new }
  let(:app) { ->(_env) { [404, { "content-type" => "text/plain" }, ["Not found"]] } }
  let(:request) { Rack::MockRequest.new(Rack::Lint.new(Rack::Healthcheck::Middleware.new(app))) }
  let(:auth) { { "HTTP_AUTHORIZATION" => "Basic #{['monitor:example-password'].pack('m0')}" } }
  let(:servers) { %w[cache-a.example:11211 cache-b.example:11211] }
  let(:check) { Rack::Healthcheck::Checks::Memcached.new("cache", servers: servers) }
  let(:client_class) { Class.new }
  let(:serializer) { Module.new }
  let(:client) { double("Dalli client", close: nil) }
  let(:versions) { servers.to_h { |server| [server, "1.6.38"] } }

  before do
    stub_const("Dalli", Module.new)
    stub_const("Dalli::Client", client_class)
    stub_const("Dalli::JSONSerializer", serializer)
    allow(check).to receive(:require).with("dalli").and_return(true)
    allow(client_class).to receive(:new).and_return(client)
    allow(client).to receive(:with_deadline).and_yield(client)
    allow(client).to receive(:version).and_return(versions)
    allow(Rack::Healthcheck).to receive(:configuration).and_return(configuration)
    configuration.basic_auth = { username: "monitor", password: "example-password" }
    configuration.checks = [check]
  end

  def detailed_report
    request.get("/healthcheck/complete", auth)
  end

  def entry(response)
    JSON.parse(response.body).fetch("checks").first
  end

  it "reports a healthy cache when every configured server replies" do
    response = detailed_report

    expect(response.status).to eq(200)
    expect(entry(response)).to include("name" => "cache", "type" => "CACHE", "status" => true, "optional" => false)
    expect(response.body).not_to include(*servers, "1.6.38")
    expect(client_class).to have_received(:new).with(servers, serializer: serializer)
    expect(client).to have_received(:with_deadline).with(1)
    expect(client).to have_received(:close).once
  end

  {
    "a missing server" => ->(replies) { replies.except(replies.keys.last) },
    "an unexpected server at the same cardinality" => ->(replies) { replies.except(replies.keys.last).merge("other:11211" => "1.6.38") },
    "an extra server" => ->(replies) { replies.merge("other:11211" => "1.6.38") },
    "a nil reply on a partial outage" => ->(replies) { replies.merge(replies.keys.last => nil) },
    "an empty version" => ->(replies) { replies.merge(replies.keys.last => "") },
    "a bare VERSION token" => ->(replies) { replies.merge(replies.keys.last => "VERSION") },
    "a non-string version" => ->(replies) { replies.merge(replies.keys.last => 123) },
    "a non-map reply" => lambda(&:to_a)
  }.each do |scenario, change|
    it "fails without a cause code for #{scenario}" do
      allow(client).to receive(:version).and_return(change.call(versions))

      response = detailed_report
      expect(response.status).to eq(503)
      expect(entry(response)).to include("status" => false)
      expect(entry(response).keys).to contain_exactly(*%w[name type status optional time])
      expect(response.body).not_to include(*servers)
      expect(client).to have_received(:close).once
    end
  end

  it "does not load or instantiate Dalli on the liveness route" do
    expect(request.get("/healthcheck").status).to eq(200)
    expect(check).not_to have_received(:require).with("dalli")
    expect(client_class).not_to have_received(:new)
  end

  it "reports a missing optional SDK as misconfigured" do
    allow(check).to receive(:require).with("dalli").and_raise(LoadError, "cannot load dalli")

    response = detailed_report
    expect(response.status).to eq(503)
    expect(entry(response)).to include("error_code" => "misconfigured")
    expect(client_class).not_to have_received(:new)
  end

  it "reports a native deadline without exposing the driver message" do
    deadline_error = stub_const("Dalli::DeadlineExceededError", Class.new(StandardError))
    allow(client).to receive(:version).and_raise(deadline_error, "private timeout context")

    response = detailed_report
    expect(response.status).to eq(503)
    expect(entry(response)).to include("error_code" => "timeout")
    expect(response.body).not_to include("private timeout context")
    expect(check.to_hash.fetch(:details)).not_to include("private timeout context")
    expect(client).to have_received(:close).once
  end

  it "does not classify or expose unexpected SDK load errors" do
    allow(check).to receive(:require).with("dalli").and_raise(NameError, "private load context")

    response = detailed_report
    expect(response.status).to eq(503)
    expect(entry(response)).not_to have_key("error_code")
    expect(check.to_hash.fetch(:details)).not_to include("private load context")
  end

  it "does not infer a cause for an unclassified driver failure" do
    allow(client).to receive(:version).and_raise(IOError, "private driver context")

    response = detailed_report
    expect(response.status).to eq(503)
    expect(entry(response)).not_to have_key("error_code")
    expect(response.body).not_to include("private driver context")
    expect(check.to_hash.fetch(:details)).not_to include("private driver context")
    expect(client).to have_received(:close).once
  end

  {
    "an empty list" => [],
    "a nil list" => nil,
    "a string instead of a list" => "localhost:11211",
    "a duplicate endpoint" => %w[localhost:11211 localhost:11211],
    "a missing port" => %w[localhost],
    "a zero port" => %w[localhost:0],
    "a noncanonical port" => %w[localhost:011211],
    "an out-of-range port" => %w[localhost:65536],
    "URI syntax" => %w[memcached://localhost:11211],
    "weighted syntax" => %w[localhost:11211:2],
    "an IPv6 address" => %w[[::1]:11211],
    "a Unix socket" => %w[/tmp/memcached.sock],
    "a non-string endpoint" => [nil],
    "a non-ASCII endpoint" => %w[caché:11211],
    "comma-separated endpoints" => %w[localhost:11211,other:11211]
  }.each do |scenario, invalid_servers|
    context "with #{scenario}" do
      let(:servers) { invalid_servers }
      let(:versions) { {} }

      it "reports misconfiguration before loading the SDK" do
        response = detailed_report
        expect(response.status).to eq(503)
        expect(entry(response)).to include("error_code" => "misconfigured")
        expect(check).not_to have_received(:require).with("dalli")
        expect(client_class).not_to have_received(:new)
      end
    end
  end

  context "when optional" do
    let(:check) { Rack::Healthcheck::Checks::Memcached.new("cache", servers: servers, optional: true) }

    it "keeps the report healthy without hiding a partial outage" do
      allow(client).to receive(:version).and_return(versions.merge(servers.last => nil))

      response = detailed_report
      expect(response.status).to eq(200)
      expect(entry(response)).to include("status" => false, "optional" => true)
    end
  end
end
