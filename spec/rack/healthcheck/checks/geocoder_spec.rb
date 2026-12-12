# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "geocoder"
require_relative "../../../support/geocoder_loopback"
require "logger"
require "socket"
require "webrick"

describe Rack::Healthcheck::Checks::Geocoder do
  let(:servers) { [] }
  let(:hits) { Hash.new(0) }
  let(:config) { { lookup: :nominatim } }
  include_context "with plain-HTTP Geocoder loopback"
  let(:geocoder_check) { described_class.new("name", config) }

  # A throwaway local API. mode: :ok, :hang, or an integer HTTP status.
  def fake_api(mode)
    server = WEBrick::HTTPServer.new(Port: 0, BindAddress: "127.0.0.1", Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
    host = "127.0.0.1:#{server.listeners.first.addr[1]}"
    server.mount_proc("/") do |_req, res|
      hits[host] += 1
      respond(mode, res)
    end
    Thread.new { server.start }
    servers << server
    host
  end

  def respond(mode, res)
    sleep 5 if mode == :hang
    res.status = mode.is_a?(Integer) ? mode : 200
    res["content-type"] = "application/json"
    res.body = mode == :ok ? '[{"lat":"50.45","lon":"30.52"}]' : "not json"
  end

  def closed_port
    server = TCPServer.new("127.0.0.1", 0)
    "127.0.0.1:#{server.addr[1]}".tap { server.close }
  end

  around do |example|
    saved = Geocoder.config.clone
    Geocoder.configure(timeout: 1, logger: Logger.new(File::NULL), lookup: :nominatim)
    example.run
  ensure
    Geocoder::Configuration.instance.data = saved
    servers.each(&:shutdown)
  end

  describe ".new" do
    it "sets type as EXTERNAL_SERVICE" do
      expect(geocoder_check.type).to eq(Rack::Healthcheck::Type::EXTERNAL_SERVICE)
    end
  end

  describe "failure codes" do
    # Geocoder raises its own errors directly; they are not wrapped around a socket error.
    it_behaves_like "an error code hook",
                    -> { described_class.new("name", config) },
                    { Geocoder::LookupTimeout.new => :timeout, Timeout::Error.new => :timeout,
                      Geocoder::NetworkError.new => :connection_error, Geocoder::ServiceUnavailable.new => :connection_error,
                      Errno::ECONNREFUSED.new => :connection_error, OpenSSL::SSL::SSLError.new => :connection_error,
                      Geocoder::ConfigurationError.new => :misconfigured, LoadError.new => :misconfigured,
                      Geocoder::InvalidApiKey.new => nil, Geocoder::RequestDenied.new => nil,
                      Geocoder::OverQueryLimitError.new => nil, Geocoder::ResponseParseError.new(nil) => nil,
                      Geocoder::InvalidRequest.new => nil, RuntimeError.new => nil }

    it "withholds a rejected key even when it is wrapped in a connection error" do
      wrapped = begin
        begin
          raise Geocoder::InvalidApiKey
        rescue Geocoder::InvalidApiKey
          raise Geocoder::NetworkError
        end
      rescue Geocoder::NetworkError => e
        e
      end

      expect(geocoder_check.send(:error_code_for, wrapped)).to be_nil
    end

    it "reports a missing geocoder gem as misconfigured" do
      hide_const("Geocoder")
      allow(geocoder_check).to receive(:require).with("geocoder").and_raise(LoadError, "cannot load such file -- geocoder")
      geocoder_check.run

      expect([geocoder_check.status, geocoder_check.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
    end
  end

  describe "#run" do
    context "when the API answers" do
      before { Geocoder.configure(nominatim: { host: fake_api(:ok) }) }

      it "is healthy without diagnostics" do
        geocoder_check.run

        expect(geocoder_check.status).to be(true)
        expect(geocoder_check.public_diagnostics).to eq({})
      end

      it "probes Geocoder's default lookup when :lookup is omitted" do
        check = described_class.new("name", {})
        check.run

        expect(check.status).to be(true)
      end
    end

    {
      "refuses connections" => [-> { closed_port }, :connection_error, "Errno::ECONNREFUSED"],
      "does not answer in time" => [-> { fake_api(:hang) }, :timeout, "Geocoder::LookupTimeout"],
      "answers 503" => [-> { fake_api(503) }, :connection_error, "Geocoder::ServiceUnavailable"],
      "answers 401" => [-> { fake_api(401) }, nil, "Geocoder::RequestDenied"],
      "answers 429" => [-> { fake_api(429) }, nil, "Geocoder::OverQueryLimitError"],
      "answers garbage" => [-> { fake_api(200) }, nil, "Geocoder::ResponseParseError"]
    }.each do |situation, (host, code, error_class)|
      context "when the API #{situation}" do
        before { Geocoder.configure(nominatim: { host: instance_exec(&host) }) }

        it "fails with the exception class and a safe error code" do
          geocoder_check.run

          expect(geocoder_check.status).to be(false)
          expect(geocoder_check.details).to eq("nominatim: #{error_class}")
          expect(geocoder_check.public_diagnostics).to eq(code ? { error_code: code } : {})
        end
      end
    end

    context "when the lookup name is not valid" do
      let(:config) { { lookup: :nope } }

      it "fails as misconfigured" do
        geocoder_check.run

        expect(geocoder_check.status).to be(false)
        expect(geocoder_check.public_diagnostics).to eq(error_code: :misconfigured)
      end
    end

    context "with several lookups" do
      let(:config) { { lookup: %i[nominatim pelias] } }

      before do
        Geocoder.configure(nominatim: { host: fake_api(:ok) }, pelias: { endpoint: closed_port, api_key: "SECRET-KEY" })
      end

      it "fails when any lookup is down and names only the failing one, without leaking keys" do
        geocoder_check.run

        expect(geocoder_check.status).to be(false)
        expect(geocoder_check.details).to eq("pelias: Errno::ECONNREFUSED")
        expect(geocoder_check.to_hash.to_s).not_to include("SECRET-KEY")
      end
    end

    context "with an ip_lookup" do
      let(:config) { { lookup: :nominatim, ip_lookup: :freegeoip } }

      before { Geocoder.configure(nominatim: { host: fake_api(:ok) }, freegeoip: { host: closed_port }) }

      it "probes the IP lookup too" do
        geocoder_check.run

        expect(geocoder_check.details).to eq("freegeoip: Errno::ECONNREFUSED")
      end
    end

    context "with several healthy lookups" do
      let(:config) { { lookup: %i[nominatim pelias] } }
      let(:store) { {} }

      before do
        Geocoder.configure(cache: store, nominatim: { host: fake_api(:ok) }, pelias: { endpoint: fake_api(:ok), api_key: "k" })
      end

      it "makes exactly one request per lookup, per run, and writes nothing to the cache" do
        2.times { geocoder_check.run }

        expect(hits.values).to eq([2, 2])
        expect(store).to be_empty
      end
    end

    context "when Geocoder has a cache" do
      let(:store) { {} }

      before do
        Geocoder.configure(cache: store, nominatim: { host: fake_api(:ok) })
        Geocoder.search("Kyiv, Ukraine", lookup: :nominatim)
        servers.each(&:shutdown)
      end

      it "does not let a cached answer hide an outage" do
        expect(store).not_to be_empty
        geocoder_check.run

        expect(geocoder_check.status).to be(false)
      end
    end

    context "with the host application's own Geocoder configuration" do
      before { Geocoder.configure(nominatim: { host: closed_port }) }

      it "does not change global configuration or the shared lookup" do
        before_config = Geocoder.config.except(:logger)
        shared = Geocoder::Lookup.get(:nominatim)

        geocoder_check.run

        expect(Geocoder.config.except(:logger)).to eq(before_config)
        expect(Geocoder.config[:always_raise]).to eq([])
        expect(Geocoder::Lookup.get(:nominatim)).to equal(shared)
        expect(Geocoder.search("Kyiv", lookup: :nominatim)).to eq([])
      end

      it "does not make concurrent host requests raise" do
        results = Array.new(4) { Thread.new { described_class.new("n", config).tap(&:run).status } }
        host = Geocoder.search("Kyiv", lookup: :nominatim)

        expect(results.map(&:value)).to all(be(false))
        expect(host).to eq([])
      end
    end
  end
end
