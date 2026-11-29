# frozen_string_literal: true

require "spec_helper"
require "rack/lint"
require "rack/mock"

describe "Detailed healthcheck access" do
  let(:configuration) { Rack::Healthcheck::Configuration.new }
  let(:fallback) { ->(_env) { [200, { "content-type" => "text/plain" }, ["host app"]] } }
  let(:mount) { nil }
  let(:request) { Rack::MockRequest.new(Rack::Lint.new(Rack::Healthcheck::Middleware.new(fallback, mount))) }
  let(:checker) { double(run: nil, keep_in_pool?: true, to_hash: { name: "dependency", status: true }) }

  before do
    allow(Rack::Healthcheck).to receive(:configuration).and_return(configuration)
    configuration.checks = [checker]
  end

  { "default" => nil, "custom" => "/internal/status" }.each do |name, base|
    describe "the unconfigured #{name} mount" do
      let(:mount) { base }

      it "returns a generic 404 without reaching the host or running probes" do
        response = request.get("#{base || '/healthcheck'}/complete")

        expect(response.status).to eq(404)
        expect(response.body).to eq("Not Found")
        expect(response["www-authenticate"]).to be_nil
        expect(response["cache-control"]).to eq("no-store")
        expect(checker).not_to have_received(:run)
      end
    end
  end

  it "disables an existing configuration if it is replaced by partial credentials" do
    configuration.basic_auth = { username: "monitor", password: "example-password" }
    configuration.basic_auth = { username: "monitor" }
    expect(checker).not_to receive(:run)

    response = request.get("/healthcheck/complete", "HTTP_AUTHORIZATION" => basic("monitor:example-password"))

    expect(response.status).to eq(404)
    expect(response.body).to eq("Not Found")
  end

  {
    "nil" => nil,
    "bare string" => "monitor:fake-secret",
    "empty hash" => {},
    "blank password" => { username: "monitor", password: " " },
    "non-string password" => { username: "monitor", password: true },
    "control in password" => { username: "monitor", password: "fake\rsecret" },
    "colon in username" => { username: "fake:monitor", password: "fake-secret" },
    "unknown option" => { username: "monitor", password: "fake-secret", unexpected: nil },
    "mixed forms" => { username: "monitor", password: "fake-secret", credentials: "monitor:fake-secret" },
    "string key" => { "credentials" => "monitor:fake-secret" },
    "missing separator" => { credentials: "monitor" },
    "missing username" => { credentials: ":fake-secret" },
    "missing password" => { credentials: "monitor:" },
    "control in combined form" => { credentials: "monitor:fake\0secret" },
    "non-string combined form" => { credentials: %i[monitor password] },
    "combined form with extra key" => { credentials: "monitor:fake-secret", unexpected: nil },
    "Base64" => { credentials: ["monitor:fake-secret"].pack("m0") },
    "authorization header" => { credentials: "Basic #{['monitor:fake-secret'].pack('m0')}" }
  }.each do |description, invalid_config|
    it "disables access for #{description} without reflecting configuration" do
      configuration.basic_auth = { username: "monitor", password: "example-password" }
      expect do
        expect { configuration.basic_auth = invalid_config }.not_to output.to_stdout
      end.not_to output.to_stderr

      response = request.get("/healthcheck/complete", "HTTP_AUTHORIZATION" => basic("monitor:example-password"))

      expect(response.status).to eq(404)
      expect(response.body).to eq("Not Found")
      expect(response["www-authenticate"]).to be_nil
      expect(response["cache-control"]).to eq("no-store")
      expect(checker).not_to have_received(:run)
    end
  end

  def basic(credentials)
    "Basic #{[credentials].pack('m0')}"
  end

  it "does not include verifier internals or credentials in configuration inspection" do
    configuration.basic_auth = { credentials: "monitor:example:password!" }

    expect(configuration.inspect).not_to match(/@(username|password)\b|example:password!/)
  end

  describe "a custom mount with valid configuration" do
    let(:mount) { "/internal/status" }
    let(:path) { "#{mount}/complete" }

    before do
      configuration.basic_auth = { credentials: "monitor:example:password!" }
    end

    it "does not accept a NUL-suffixed version of a valid credential pair" do
      response = request.get(path, "HTTP_AUTHORIZATION" => basic("monitor:example:password!\0"))

      expect(response.status).to eq(401)
      expect(checker).not_to have_received(:run)
    end

    valid_token = ["monitor:example:password!"].pack("m0")
    {
      "missing" => nil,
      "wrong password" => "Basic #{['monitor:wrong'].pack('m0')}",
      "wrong username" => "Basic #{['wrong:example:password!'].pack('m0')}",
      "invalid Base64" => "Basic %#{valid_token}",
      "missing padding" => "Basic #{valid_token.delete_suffix('=')}",
      "noncanonical padding bits" => "Basic #{valid_token.sub(/Q==\z/, 'R==')}",
      "duplicate" => "Basic #{valid_token}, Basic #{valid_token}",
      "trailing whitespace" => "Basic #{valid_token} "
    }.each do |description, header|
      it "challenges requests with #{description} credentials without running probes" do
        options = header ? { "HTTP_AUTHORIZATION" => header } : {}

        response = request.get(path, options)

        expect(checker).not_to have_received(:run)
        expect(response.status).to eq(401)
        expect(response["www-authenticate"]).to eq('Basic realm="Healthcheck"')
        expect(response["cache-control"]).to eq("no-store")
      end
    end

    ["Basic", "Basic #{['monitor'].pack('m0')}", "Bearer token"].each do |header|
      it "returns Rack's bad-request response without running probes for #{header.inspect}" do
        response = request.get(path, "HTTP_AUTHORIZATION" => header)

        expect(response.status).to eq(400)
        expect(response["cache-control"]).to eq("no-store")
        expect(checker).not_to have_received(:run)
      end
    end

    it "uses Rack's challenge without accepting alternate authorization headers" do
      response = request.get(path, "X-HTTP_AUTHORIZATION" => basic("monitor:example:password!"))

      expect(response.status).to eq(401)
      expect(response["www-authenticate"]).to eq('Basic realm="Healthcheck"')
      expect(response.body).to be_empty
      expect(checker).not_to have_received(:run)
    end

    %w[POST DELETE].each do |method|
      it "passes #{method} requests to the detailed route through to the application" do
        response = request.request(method, path, "HTTP_AUTHORIZATION" => basic("monitor:example:password!"))

        expect([response.status, response.body]).to eq([200, "host app"])
        expect(checker).not_to have_received(:run)
      end
    end

    it "compares both configured values even when the username is incorrect" do
      allow(Rack::Utils).to receive(:secure_compare).and_call_original

      response = request.get(path, "HTTP_AUTHORIZATION" => basic("wrong:example:password!"))

      expect(response.status).to eq(401)
      expect(Rack::Utils).to have_received(:secure_compare).with("wrong", "monitor").once
      expect(Rack::Utils).to have_received(:secure_compare).with("example:password!", "example:password!").once
      expect(checker).not_to have_received(:run)
    end

    it "accepts valid credentials with a colon in the password and a case-insensitive scheme" do
      response = request.get(path, "HTTP_AUTHORIZATION" => basic("monitor:example:password!").sub("Basic", "bAsIc"))

      expect(response.status).to eq(200)
      expect(response["cache-control"]).to eq("no-store")
      expect(checker).to have_received(:run).once
    end
  end
end
