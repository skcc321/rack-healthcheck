# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "aws-sdk-s3"
require "socket"

real_resource = Aws::S3::Resource

describe Rack::Healthcheck::Checks::S3 do
  let(:s3_check) { described_class.new("name", bucket: "bucket") }
  let(:objects) { [] }
  let(:bucket) { double }

  before do
    stub_const("Aws::S3::Resource", Class.new)
    allow(Aws::S3::Resource).to receive(:new).and_return(double(bucket: bucket))
    allow(bucket).to receive(:object) do |key|
      double(upload_file: true, delete: true).tap { |object| objects << [key, object] }
    end
  end

  describe ".new" do
    it "sets type as STORAGE" do
      expect(s3_check.type).to eq(Rack::Healthcheck::Type::STORAGE)
    end
  end

  describe "#run" do
    it "uploads and deletes the probe object" do
      s3_check.run

      expect(s3_check.status).to be(true)
      expect(objects.size).to eq(1)
      expect(objects.first.last).to have_received(:upload_file)
      expect(objects.first.last).to have_received(:delete)
    end

    it "uses a different key on every run so concurrent probes do not collide" do
      uploads = Queue.new
      release = Queue.new
      allow(bucket).to receive(:object) do |key|
        double(delete: true).tap do |object|
          allow(object).to receive(:upload_file) do
            uploads << key
            release.pop
          end
        end
      end
      checks = [s3_check, described_class.new("other", bucket: "bucket")]
      workers = checks.map { |check| Thread.new { check.run } }

      keys = Timeout.timeout(5) { Array.new(2) { uploads.pop } }
      expect(keys.uniq.size).to eq(2)
      expect(keys).to all(start_with("rack-healthcheck/"))

      workers.size.times { release << true }
      Timeout.timeout(5) { workers.each(&:value) }
      expect(checks.map(&:status)).to eq([true, true])
    ensure
      workers&.each { |worker| worker.kill.join }
    end

    it "does not leave temporary files open" do
      files = []
      allow(bucket).to receive(:object) do
        double(delete: true).tap { |o| allow(o).to receive(:upload_file) { |file| files << file } }
      end

      s3_check.run

      expect(files.size).to eq(1)
      expect(files.first).to be_closed
      expect(File.exist?(files.first.path)).to be(false)
    end

    it "sets status to false when the upload fails" do
      object = double(delete: true)
      temporary_files = []
      allow(bucket).to receive(:object).and_return(object)
      allow(object).to receive(:upload_file) do |file|
        temporary_files << file
        raise IOError, "denied"
      end

      s3_check.run

      expect(s3_check.status).to be(false)
      expect(s3_check.details).to eq("denied")
      expect(object).not_to have_received(:delete)
      expect(temporary_files.size).to eq(1)
      expect(temporary_files.first).to be_closed
      expect(File.exist?(temporary_files.first.path)).to be(false)
    end
  end

  describe "failure codes" do
    def run_check(config = { bucket: "bucket" })
      check = described_class.new("name", config)
      check.run
      [check.status, check.public_diagnostics]
    end

    it "rejects an invalid client as misconfigured before building a resource" do
      expect(run_check(bucket: "bucket", client: false)).to eq([false, { error_code: :misconfigured }])
      expect(Aws::S3::Resource).not_to have_received(:new)
    end

    it "requires a bucket even when the client is valid" do
      client = Aws::S3::Client.new(stub_responses: true)

      expect(run_check(client: client)).to eq([false, { error_code: :misconfigured }])
      expect(Aws::S3::Resource).not_to have_received(:new)
    end

    it "builds the resource from the supplied client and ignores an unusable global endpoint" do
      client = Aws::S3::Client.new(stub_responses: true)
      allow(Aws).to receive(:config).and_return(s3: { endpoint: "localhost:9000" })

      expect(run_check(bucket: "bucket", client: client)).to eq([true, {}])
      expect(Aws::S3::Resource).to have_received(:new).with(client: client)
    end

    it "rejects an object that impersonates an S3 client" do
      impostor = Object.new
      allow(impostor).to receive(:is_a?).with(Aws::S3::Client).and_return(true)

      expect(run_check(bucket: "bucket", client: impostor)).to eq([false, { error_code: :misconfigured }])
      expect(Aws::S3::Resource).not_to have_received(:new)
    end

    def self.bucket_error(klass, status)
      context = Seahorse::Client::RequestContext.new
      context.http_response.signal_headers(status, {})
      klass.new(context, "secret")
    end

    # Answer the upload with an S3 error document. Any unexpected second request fails instead of reusing it.
    def with_s3_error_response(status, code)
      TCPServer.open("127.0.0.1", 0) do |server|
        thread = Thread.new { write_s3_error_response(server.accept, status, code) }
        yield "http://127.0.0.1:#{server.addr[1]}"
        raise "expected one S3 request" unless thread.join(2)
      ensure
        thread.kill.join if thread&.alive?
      end
    end

    def write_s3_error_response(socket, status, code)
      body = %(<?xml version="1.0"?><Error><Code>#{code}</Code><Message>secret-bucket</Message></Error>)
      nil while (line = socket.gets) && line != "\r\n"
      socket.write("HTTP/1.1 #{status} X\r\nContent-Type: application/xml\r\nContent-Length: #{body.bytesize}\r\n" \
                   "Connection: close\r\n\r\n#{body}")
    ensure
      socket.close
    end

    it_behaves_like "an error code hook",
                    -> { described_class.new("name", bucket: "bucket") },
                    { Timeout::Error.new => :timeout, Errno::ECONNREFUSED.new => :connection_error,
                      Net::HTTPBadResponse.new => :connection_error,
                      described_class.const_get(:ConfigurationError, false).new => :misconfigured, LoadError.new => :misconfigured,
                      bucket_error(Aws::S3::Errors::NoSuchBucket, 404) => :misconfigured,
                      bucket_error(Aws::S3::Errors::InvalidBucketName, 400) => :misconfigured,
                      Aws::S3::Errors::AccessDenied.new(nil, "secret") => nil,
                      Aws::S3::Errors::InvalidAccessKeyId.new(nil, "secret") => nil,
                      Aws::S3::Errors::SignatureDoesNotMatch.new(nil, "secret") => nil,
                      Aws::S3::Errors::ExpiredToken.new(nil, "secret") => nil,
                      Aws::Errors::MissingCredentialsError.new => nil,
                      Aws::S3::Errors::InternalError.new(nil, "secret") => nil, Aws::S3::Errors::SlowDown.new(nil, "secret") => nil,
                      ArgumentError.new => nil, URI::InvalidURIError.new => nil, RuntimeError.new => nil }

    context "with the errors aws-sdk-s3 actually raises" do
      let(:check) { described_class.new("name", bucket: "bucket") }

      # Seahorse keeps the socket error in #original_error and sets no #cause.
      def networking_error(original)
        Seahorse::Client::NetworkingError.new(original, "private context")
      end

      {
        "refused" => [Errno::ECONNREFUSED, :connection_error],
        "unresolvable host" => [Socket::ResolutionError, :connection_error],
        "no answer" => [Net::ReadTimeout, :timeout],
        "no answer while connecting" => [Net::OpenTimeout, :timeout],
        "TLS to a plain port" => [OpenSSL::SSL::SSLError, :connection_error],
        "dropped connection" => [Errno::ECONNRESET, :connection_error]
      }.each do |label, (original, code)|
        it "maps #{label} to #{code.inspect}" do
          expect(check.send(:error_code_for, networking_error(original.new("private context")))).to eq(code)
        end
      end
    end

    context "with a rejected key wrapped in a connection error" do
      let(:check) { described_class.new("name", bucket: "bucket") }

      def networking_error(original)
        Seahorse::Client::NetworkingError.new(original, "private context")
      end

      [Aws::S3::Errors::AccessDenied, Aws::S3::Errors::InvalidAccessKeyId, Aws::S3::Errors::SignatureDoesNotMatch,
       Aws::S3::Errors::ExpiredToken, Aws::S3::Errors::InvalidToken, Aws::S3::Errors::AllAccessDisabled,
       Aws::S3::Errors::RequestTimeTooSkewed, Aws::S3::Errors::AuthorizationHeaderMalformed,
       Aws::S3::Errors::TokenRefreshRequired].each do |klass|
        it "withholds #{klass.name.split('::').last}" do
          error = chained(networking_error(Errno::ECONNREFUSED.new), klass.new(nil, "private context"))

          expect(check.send(:error_code_for, error)).to be_nil
        end
      end

      [Aws::Errors::MissingCredentialsError, Aws::Sigv4::Errors::MissingCredentialsError,
       Aws::Errors::NoSuchProfileError, Aws::Errors::InvalidProcessCredentialsPayload,
       Aws::Errors::InvalidSSOCredentials].each do |klass|
        it "withholds #{klass.name}" do
          expect(check.send(:error_code_for, chained(networking_error(Errno::ECONNREFUSED.new), klass.new))).to be_nil
        end
      end
    end

    shared_context "with a real client" do
      around do |example|
        saved = Aws.config.dup
        Aws.config.replace(region: "us-east-1", credentials: Aws::Credentials.new("key", "secret"), force_path_style: true,
                           retry_mode: "standard", max_attempts: 1, http_open_timeout: 0.5, http_read_timeout: 1)
        example.run
      ensure
        Aws.config.replace(saved)
      end

      before { stub_const("Aws::S3::Resource", real_resource) }

      let(:closed_port) { TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] } }

      def failure_for(endpoint)
        Aws.config[:endpoint] = endpoint
        run_check
      end
    end

    context "with a real client against local sockets" do
      include_context "with a real client"

      it "reports a refused connection as connection_error" do
        expect(failure_for("http://127.0.0.1:#{closed_port}")).to eq([false, { error_code: :connection_error }])
      end

      it "reports an unresolvable host as connection_error" do
        Aws.config[:http_open_timeout] = 3
        expect(failure_for("http://nonexistent.invalid:9000")).to eq([false, { error_code: :connection_error }])
      end

      it "reports a server that never answers as timeout" do
        TCPServer.open("127.0.0.1", 0) do |silent|
          expect(failure_for("http://127.0.0.1:#{silent.addr[1]}")).to eq([false, { error_code: :timeout }])
        end
      end
    end

    context "with a real client against a non-HTTP listener" do
      include_context "with a real client"

      it "reports a server that does not speak HTTP as connection_error" do
        TCPServer.open("127.0.0.1", 0) do |server|
          thread = Thread.new do
            client = server.accept
            client.gets
            client.write("garbage\r\n\r\n")
          ensure
            client&.close
          end
          expect(failure_for("http://127.0.0.1:#{server.addr[1]}")).to eq([false, { error_code: :connection_error }])
        ensure
          thread&.kill&.join
        end
      end
    end

    context "with a real client against an S3 error response" do
      include_context "with a real client"

      it "reports a missing bucket as misconfigured and keeps the bucket name out of the output" do
        with_s3_error_response(404, "NoSuchBucket") do |endpoint|
          result = failure_for(endpoint)

          expect(result).to eq([false, { error_code: :misconfigured }])
          expect(result.to_s).not_to include("secret-bucket")
        end
      end

      [[403, "AccessDenied"], [403, "InvalidAccessKeyId"], [403, "SignatureDoesNotMatch"], [500, "InternalError"],
       [400, "NoSuchBucket"], [404, "InvalidBucketName"], [403, "NoSuchBucket"], [429, "InvalidBucketName"],
       [500, "NoSuchBucket"]].each do |status, code|
        it "publishes no code for HTTP #{status} with #{code}" do
          with_s3_error_response(status, code) do |endpoint|
            expect(failure_for(endpoint)).to eq([false, {}])
          end
        end
      end
    end

    context "with a real client and an unusable configuration" do
      include_context "with a real client"

      it "publishes no code when no credentials are configured" do
        Aws.config[:credentials] = nil
        allow(Aws::CredentialProviderChain).to receive(:new).and_return(double(resolve: nil))

        expect(failure_for("http://127.0.0.1:#{closed_port}")).to eq([false, {}])
      end

      it "reports an unusable endpoint as misconfigured" do
        expect(failure_for("not a url")).to eq([false, { error_code: :misconfigured }])
      end

      it "reports a missing region as misconfigured" do
        Aws.config[:region] = nil
        stub_const("ENV", ENV.to_h.except("AWS_REGION", "AWS_DEFAULT_REGION", "AWS_CONFIG_FILE", "AWS_PROFILE"))
        allow(Aws.shared_config).to receive(:region).and_return(nil)

        expect(failure_for("http://127.0.0.1:#{closed_port}")).to eq([false, { error_code: :misconfigured }])
      end
    end

    context "with a real client and a configuration the SDK rejects" do
      include_context "with a real client"

      it "reports a region the SDK rejects as misconfigured" do
        Aws.config[:region] = "bad_region!"

        expect(run_check).to eq([false, { error_code: :misconfigured }])
      end

      # Credential providers raise these while the client is built (the container provider rejects a URI that is
      # not http(s) with an ArgumentError and one it cannot parse with a URI::InvalidURIError). Raised here directly
      # so that the example does not depend on the credentials of the machine it runs on.
      [ArgumentError, URI::InvalidURIError].each do |klass|
        it "publishes no code for #{klass} raised while resolving credentials" do
          allow(Aws::S3::Resource).to receive(:new).and_raise(klass, "bad credential source")

          expect(failure_for("http://127.0.0.1:#{closed_port}")).to eq([false, {}])
        end
      end

      it "reports a blank bucket option as misconfigured" do
        Aws.config[:endpoint] = "http://127.0.0.1:#{closed_port}"

        expect(run_check(bucket: "  ")).to eq([false, { error_code: :misconfigured }])
      end
    end

    context "with a real client and an endpoint the SDK cannot use" do
      include_context "with a real client"

      ["localhost:9000", "minio", "ftp://x", "", "http://bad host", "http://[::1", "http://:9000"].each do |endpoint|
        it "reports the endpoint #{endpoint.inspect} as misconfigured" do
          expect(failure_for(endpoint)).to eq([false, { error_code: :misconfigured }])
        end
      end

      it "reads the endpoint from Aws.config[:s3] first: a bad one there is misconfigured" do
        Aws.config[:s3] = { endpoint: "localhost:9000" }

        expect(run_check).to eq([false, { error_code: :misconfigured }])
      end

      it "uses the default endpoint validation with an explicit nil client" do
        Aws.config[:s3] = { endpoint: "localhost:9000" }

        expect(run_check(bucket: "bucket", client: nil)).to eq([false, { error_code: :misconfigured }])
      end

      it "ignores a bad global endpoint when Aws.config[:s3] has a usable one" do
        Aws.config[:endpoint] = "localhost:9000"
        Aws.config[:s3] = { endpoint: "http://127.0.0.1:#{closed_port}" }

        expect(run_check).to eq([false, { error_code: :connection_error }])
      end

      it "reports a missing bucket option as misconfigured" do
        Aws.config[:endpoint] = "http://127.0.0.1:#{closed_port}"

        expect(run_check({})).to eq([false, { error_code: :misconfigured }])
      end
    end

    context "with an endpoint from the SDK environment" do
      include_context "with a real client"

      it "does not classify a malformed environment-sourced endpoint as misconfigured" do
        stub_const("ENV", ENV.to_h.merge("AWS_ENDPOINT_URL_S3" => "not a url", "AWS_IGNORE_CONFIGURED_ENDPOINT_URLS" => "false"))

        expect(run_check).to eq([false, {}])
      end

      it "does not validate a global endpoint masked by an explicit nil service default" do
        stub_const("ENV", ENV.to_h.merge("AWS_ENDPOINT_URL_S3" => "not a url", "AWS_IGNORE_CONFIGURED_ENDPOINT_URLS" => "false"))
        Aws.config[:s3] = { endpoint: nil }
        Aws.config[:endpoint] = "localhost:9000"

        # With an explicit nil, the SDK ignores both lower-precedence values and resolves its default endpoint.
        # Stub that default at the client's HTTP transport so no external request is made.
        allow(Seahorse::Client::NetHttp::Handler).to receive(:new).and_raise(Errno::ECONNREFUSED)
        expect(run_check).to eq([false, { error_code: :connection_error }])
      end
    end

    it "reports a missing aws-sdk-s3 gem as misconfigured, even though the hook cannot resolve the client constants" do
      hide_const("Aws")
      check = described_class.new("name", bucket: "bucket")
      allow(check).to receive(:require).with("aws-sdk-s3").and_raise(LoadError, "cannot load such file -- aws-sdk-s3")
      check.run

      expect([check.status, check.public_diagnostics]).to eq([false, { error_code: :misconfigured }])
    end

    it "does not call a stray ArgumentError from the upload a misconfiguration" do
      object = double(delete: true)
      allow(object).to receive(:upload_file).and_raise(ArgumentError, "bug elsewhere")
      allow(bucket).to receive(:object).and_return(object)

      expect(run_check).to eq([false, {}])
    end
  end
end
