# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "geocoder"
require_relative "../../../support/geocoder_loopback"
require "logger"
require "socket"
require "webrick"

# Listener plus the connections it is holding open.
SilentServer = Struct.new(:listener, :clients) do
  def shutdown
    clients.each(&:close)
    listener.close
  end
end

# Runs the Geocoder check against real loopback servers (WEBrick and raw TCP listeners), so the exceptions come from
# Geocoder and Net::HTTP themselves. Nothing here sleeps: a "silent" server accepts and never answers, and the check's
# own (short) Geocoder timeout is what ends the request. Error chains that a loopback server cannot produce are built
# with the ErrorChains fixtures and run through the same check.
describe Rack::Healthcheck::Checks::Geocoder, "against local servers" do
  let(:servers) { [] }
  let(:hits) { Hash.new(0) }
  let(:config) { { lookup: :nominatim } }
  include_context "with plain-HTTP Geocoder loopback"
  let(:check) { described_class.new("name", config) }
  let(:codes) { Rack::Healthcheck::Checks::ErrorCode::CODES }

  # status 200 answers a valid result; :garbage answers 200 with a body that is not JSON.
  def web_server(status = 200)
    server = WEBrick::HTTPServer.new(Port: 0, BindAddress: "127.0.0.1", Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
    host = "127.0.0.1:#{server.listeners.first.addr[1]}"
    server.mount_proc("/") { |req, res| answer(req, res, host, status) }
    Thread.new { server.start }
    servers << server
    host
  end

  def answer(req, res, host, status)
    hits[host] += 1
    res.status = status == :garbage ? 200 : status
    res["content-type"] = "application/json"
    res.body = req.path.start_with?("/v1/") && status == 200 ? '{"features":[]}' : body_for(status)
  end

  # Failing statuses carry a valid JSON error body, as real vendors send, so only the status can reveal the failure.
  def body_for(status)
    return "not json" if status == :garbage

    status == 200 ? '[{"lat":"50.45","lon":"30.52"}]' : '{"error":"nope"}'
  end

  # Accepts connections, reads the request and never answers; closed in the teardown.
  def silent_server
    listener = TCPServer.new("127.0.0.1", 0)
    server = SilentServer.new(listener, [])
    Thread.new { hold_connections(server) }
    servers << server
    "127.0.0.1:#{listener.addr[1]}"
  end

  def hold_connections(server)
    loop do
      client = server.listener.accept
      hits["silent"] += 1
      server.clients << client
      client.readpartial(1024)
    end
  rescue IOError, SystemCallError
    nil
  end

  def closed_port
    server = TCPServer.new("127.0.0.1", 0)
    "127.0.0.1:#{server.addr[1]}".tap { server.close }
  end

  def outcome
    check.run
    [check.status, check.public_diagnostics]
  end

  around do |example|
    saved = Geocoder.config.clone
    Geocoder.configure(timeout: 0.2, logger: Logger.new(File::NULL), lookup: :nominatim)
    example.run
  ensure
    Geocoder::Configuration.instance.data = saved
    servers.each(&:shutdown)
  end

  context "when the server is healthy" do
    before { Geocoder.configure(nominatim: { host: web_server }) }

    it "is healthy and publishes no diagnostics" do
      expect(outcome).to eq([true, {}])
    end
  end

  context "when no lookup is configured" do
    let(:config) { {} }

    it "probes Geocoder's default lookup, once, and is healthy" do
      Geocoder.configure(nominatim: { host: web_server })

      expect(outcome).to eq([true, {}])
      expect(hits.values).to eq([1])
    end

    it "reports the default lookup being down" do
      Geocoder.configure(nominatim: { host: closed_port })

      expect(outcome).to eq([false, { error_code: :connection_error }])
    end
  end

  context "when the server is down" do
    before { Geocoder.configure(nominatim: { host: closed_port }) }

    it "publishes connection_error for a closed port" do
      expect(outcome).to eq([false, { error_code: :connection_error }])
    end
  end

  context "when the server accepts but never answers" do
    before { Geocoder.configure(nominatim: { host: silent_server }) }

    it "publishes timeout without hammering the vendor" do
      expect(outcome).to eq([false, { error_code: :timeout }])
      # Net::HTTP would re-send an idempotent GET once after a read timeout; the probe disables that.
      expect(hits["silent"]).to eq(1)
    end
  end

  context "when the host does not resolve" do
    before { Geocoder.configure(nominatim: { host: "nonexistent.invalid" }) }

    it "publishes connection_error" do
      expect(outcome).to eq([false, { error_code: :connection_error }])
    end
  end

  context "when the server answers 503" do
    before { Geocoder.configure(nominatim: { host: web_server(503) }) }

    it "publishes connection_error" do
      expect(outcome).to eq([false, { error_code: :connection_error }])
    end
  end

  [500, 502, 504].each do |status|
    context "when the server answers #{status} with a valid JSON body" do
      before { Geocoder.configure(nominatim: { host: web_server(status) }) }

      it "publishes connection_error" do
        expect(outcome).to eq([false, { error_code: :connection_error }])
      end
    end
  end

  context "when the configuration is wrong" do
    context "with an unknown lookup name" do
      let(:config) { { lookup: :nope } }

      it "publishes misconfigured" do
        expect(outcome).to eq([false, { error_code: :misconfigured }])
      end
    end

    context "with an unparseable proxy URL" do
      before { Geocoder.configure(nominatim: { host: web_server }, http_proxy: "http://bad host:1") }

      it "publishes misconfigured without sending a request" do
        expect(outcome).to eq([false, { error_code: :misconfigured }])
        expect(hits).to be_empty
      end
    end
  end

  context "when one lookup's own library cannot be loaded" do
    context "with several lookups" do
      let(:config) { { lookup: %i[pelias nominatim] } }

      before do
        Geocoder.configure(nominatim: { host: web_server })
        allow(Geocoder::Lookup).to receive(:get).and_wrap_original do |original, name|
          raise LoadError, "cannot load such file -- vendor_gem" if name == :pelias

          original.call(name)
        end
      end

      it "publishes misconfigured and still probes the other lookups" do
        expect(outcome).to eq([false, { error_code: :misconfigured }])
        expect(hits.values).to eq([1])
      end
    end
  end

  context "when an API key is missing" do
    context "with a street lookup" do
      let(:config) { { lookup: :bing } }

      before { Geocoder.configure(bing: { api_key: nil }) }

      it "publishes misconfigured without sending a request, whatever the global default lookup is" do
        expect(outcome).to eq([false, { error_code: :misconfigured }])
        expect(hits).to be_empty
      end

      it "does not blame a keyless lookup because the global default needs a key" do
        Geocoder.configure(lookup: :bing, bing: { api_key: "k" }, nominatim: { host: web_server })

        expect(described_class.new("name", lookup: :nominatim).tap(&:run).status).to be(true)
      end
    end

    context "with an IP lookup" do
      let(:config) { { lookup: :nominatim, ip_lookup: :ip2location_io } }

      before { Geocoder.configure(nominatim: { host: web_server }, ip2location_io: { api_key: nil }) }

      it "publishes misconfigured even though the global IP lookup needs no key" do
        expect(outcome).to eq([false, { error_code: :misconfigured }])
        expect(hits.values).to eq([1])
      end
    end
  end

  # Withheld: a credential problem must not read as an outage or as a misconfiguration.
  context "when the server answers 401" do
    before { Geocoder.configure(nominatim: { host: web_server(401) }) }

    it "fails and publishes no code" do
      expect(outcome).to eq([false, {}])
      expect(check.details).to eq("nominatim: Geocoder::RequestDenied")
    end
  end

  context "when the server answers 403 with a valid JSON body" do
    before { Geocoder.configure(nominatim: { host: web_server(403) }) }

    it "fails and publishes no code" do
      expect(outcome).to eq([false, {}])
      expect(check.details).to eq("nominatim: Geocoder::RequestDenied")
    end
  end

  [429, :garbage].each do |status|
    context "when the server answers #{status}, which Geocoder does not map to a recognised failure" do
      before { Geocoder.configure(nominatim: { host: web_server(status) }) }

      it "fails and publishes no code" do
        expect(outcome).to eq([false, {}])
      end
    end
  end

  context "when one lookup is down and another is denied" do
    before do
      Geocoder.configure(nominatim: { host: closed_port }, pelias: { endpoint: web_server(401), api_key: "k" })
    end

    [%i[nominatim pelias], %i[pelias nominatim]].each do |order|
      context "with the lookups ordered #{order.join(', ')}" do
        let(:config) { { lookup: order } }

        it "withholds the code whichever failure comes first" do
          expect(outcome).to eq([false, {}])
        end
      end
    end
  end

  context "when a lookup is rejected behind a connection error (fake HTTP, wrapped chain)" do
    before do
      Geocoder.configure(nominatim: { host: "127.0.0.1:1" })
      allow(Net::HTTP).to receive(:start).and_raise(chained(Geocoder::NetworkError, Geocoder::InvalidApiKey))
    end

    it "withholds the code" do
      expect(outcome).to eq([false, {}])
    end
  end

  context "when Net::HTTP raises wrapped errors (fake HTTP)" do
    before { Geocoder.configure(nominatim: { host: "127.0.0.1:1" }) }

    {
      "a timeout wrapped in a connection error" => [[Geocoder::NetworkError, Net::OpenTimeout], :timeout],
      "a refused connection under a Geocoder error" => [[Geocoder::NetworkError, Errno::ECONNREFUSED], :connection_error],
      "a TLS failure" => [[OpenSSL::SSL::SSLError], :connection_error],
      "a configuration error wrapping nothing known" => [[Geocoder::ConfigurationError], :misconfigured],
      "a missing library" => [[LoadError], :misconfigured],
      "a permission failure wrapped in a timeout" => [[Net::ReadTimeout, Geocoder::RequestDenied], nil],
      "an unknown error" => [[RuntimeError], nil]
    }.each do |label, (items, code)|
      it "maps #{label} to #{code.inspect}" do
        allow(Net::HTTP).to receive(:start).and_raise(chained(*items))

        expect(outcome).to eq([false, code ? { error_code: code } : {}])
      end
    end
  end

  describe "the published contract" do
    it "only ever publishes codes from the closed vocabulary" do
      published = [closed_port, silent_server, web_server(503), web_server(401), web_server(429)].map do |host|
        Geocoder.configure(nominatim: { host: host })
        described_class.new("name", config).tap(&:run).public_diagnostics[:error_code]
      end

      expect(published).to eq([:connection_error, :timeout, :connection_error, nil, nil])
      expect(published.compact - codes).to be_empty
    end
  end

  describe "quota" do
    context "with several healthy lookups" do
      let(:config) { { lookup: %i[nominatim pelias] } }
      let(:store) { {} }

      before do
        Geocoder.configure(cache: store, nominatim: { host: web_server }, pelias: { endpoint: web_server, api_key: "k" })
      end

      it "sends one request per vendor per run and caches nothing, so each run sends new ones" do
        check.run
        expect(check.status).to be(true)
        expect(hits.values).to eq([1, 1])

        check.run
        expect(hits.values).to eq([2, 2])
        expect(store).to be_empty
      end
    end

    context "with an ip_lookup" do
      let(:config) { { lookup: :pelias, ip_lookup: :nominatim } }

      before { Geocoder.configure(pelias: { endpoint: web_server, api_key: "k" }, nominatim: { host: web_server }) }

      it "probes each vendor once" do
        check.run
        expect(check.status).to be(true)

        expect(hits.values).to eq([1, 1])
      end
    end

    context "with a failing lookup" do
      let(:config) { { lookup: %i[nominatim pelias] } }

      before { Geocoder.configure(nominatim: { host: web_server(503) }, pelias: { endpoint: web_server, api_key: "k" }) }

      it "does not retry the failing vendor and still probes the other" do
        check.run

        expect(hits.values).to eq([1, 1])
      end
    end
  end
end
