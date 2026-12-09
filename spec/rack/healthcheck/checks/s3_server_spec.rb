# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "aws-sdk-s3"
require "securerandom"
require "socket"
require "tempfile"

# Runs the S3 check against a real S3 server (MinIO). CI starts it from spec/compose.yaml (the image is pinned
# there); locally start it the same way and export the variables listed at the top of that file:
#   docker compose -f spec/compose.yaml up --detach --wait minio
#   S3_TEST_ENDPOINT=http://127.0.0.1:9000 S3_TEST_ACCESS_KEY=healthcheck S3_TEST_SECRET_KEY=healthcheck-dev \
#     S3_TEST_BUCKET=healthcheck-test bundle exec rspec spec/rack/healthcheck/checks/s3_server_spec.rb
# Use a disposable MinIO bucket. Without these variables the MinIO examples skip locally and fail in CI.
# The check reads client settings from Aws.config, so every example sets and restores that.
#
# The loopback transport and HTTP/CONNECT examples run without MinIO.
describe Rack::Healthcheck::Checks::S3, "against a real server" do
  let(:allowed_codes) { %i[timeout connection_error misconfigured] }
  let(:endpoint) { ENV.fetch("S3_TEST_ENDPOINT", nil) }
  let(:access_key) { ENV.fetch("S3_TEST_ACCESS_KEY", nil) }
  let(:secret_key) { ENV.fetch("S3_TEST_SECRET_KEY", nil) }
  let(:bucket) { ENV.fetch("S3_TEST_BUCKET", nil) }

  around do |example|
    saved = Aws.config.dup
    Aws.config.replace(region: "us-east-1", force_path_style: true, retry_mode: "standard", max_attempts: 1, http_open_timeout: 2,
                       http_read_timeout: 2, credentials: Aws::Credentials.new("unused", "unused"))
    example.run
  ensure
    Aws.config.replace(saved)
  end

  def configure(**settings)
    Aws.config.update(settings)
  end

  # Runs the whole check and returns what the endpoint publishes.
  def result_for(bucket_name, **)
    check = described_class.new("name", bucket: bucket_name, **)
    check.run
    [check.status, check.public_diagnostics]
  end

  # What the real client raises for the probe, so the mapping is tested against real exceptions.
  def failure_for(bucket_name)
    object = Aws::S3::Resource.new.bucket(bucket_name).object("rack-healthcheck/#{SecureRandom.uuid}.txt")
    Tempfile.create("rack-healthcheck") { |file| object.upload_file(file) }
    raise "the server did not fail"
  rescue Aws::Errors::ServiceError, Seahorse::Client::NetworkingError, Net::HTTPExceptions => e
    e
  end

  def with_status_server(status, method:, truncated: false)
    TCPServer.open("127.0.0.1", 0) do |server|
      replies = Thread.new { 2.times { respond_with_status(server.accept, status, method, truncated ? 10 : 0) } }
      yield "http://127.0.0.1:#{server.addr[1]}"
      raise "expected two #{method} requests" unless replies.join(2)
    ensure
      replies.kill.join if replies&.alive?
    end
  end

  def respond_with_status(client, status, method, length)
    request = client.gets
    raise "expected #{method} request" unless request&.start_with?("#{method} ")

    nil while (line = client.gets) && line != "\r\n"
    client.write("HTTP/1.1 #{status} Failure\r\nContent-Length: #{length}\r\nConnection: close\r\n\r\n")
  ensure
    client.close
  end

  def code_for(error)
    described_class.new("name", bucket: "bucket").send(:error_code_for, error)
  end

  context "with a refused connection" do
    it "reports a refused connection as connection_error" do
      closed = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
      configure(endpoint: "http://127.0.0.1:#{closed}")

      error = failure_for("bucket")

      expect(error).to be_a(Seahorse::Client::NetworkingError)
      expect(error.original_error).to be_a(Errno::ECONNREFUSED)
      expect(code_for(error)).to eq(:connection_error)
      expect(result_for("bucket")).to eq([false, { error_code: :connection_error }])
    end
  end

  context "with CONNECT status responses on loopback" do
    [301, 403, 407, 500, 503].each do |status|
      it "withholds CONNECT status #{status}, including when Seahorse wraps it" do
        with_status_server(status, method: "CONNECT") do |proxy|
          configure(endpoint: "https://s3.invalid", http_proxy: proxy)

          error = failure_for("bucket")
          underlying = error.is_a?(Seahorse::Client::NetworkingError) ? error.original_error : error
          expect(underlying).to be_a(Net::HTTPExceptions)
          expect(underlying.response.code).to eq(status.to_s)
          expect(result_for("bucket")).to eq([false, {}])
        end
      end
    end
  end

  context "with origin status responses on loopback" do
    [301, 400, 401, 403, 404, 407, 429, 500, 503].each do |status|
      it "withholds a bare HTTP #{status} response from the endpoint" do
        with_status_server(status, method: "PUT") do |origin|
          configure(endpoint: origin)

          error = failure_for("bucket")
          expect(error).to be_a(Aws::Errors::ServiceError)
          expect(error.context.http_response.status_code).to eq(status)
          expect(result_for("bucket")).to eq([false, {}])
        end
      end
    end
  end

  context "with a truncated response on loopback" do
    [200, 403, 500].each do |status|
      it "withholds a truncated HTTP #{status} response because Seahorse loses the status" do
        with_status_server(status, method: "PUT", truncated: true) do |origin|
          configure(endpoint: origin)

          error = failure_for("bucket")
          expect(error).to be_a(Seahorse::Client::NetworkingError)
          expect(error.original_error).to be_a(Seahorse::Client::NetHttp::Handler::TruncatedBodyError)
          expect(result_for("bucket")).to eq([false, {}])
        end
      end
    end
  end

  context "with a silent listener" do
    it "reports a listener that accepts but never answers as timeout" do
      TCPServer.open("127.0.0.1", 0) do |silent|
        accepted = []
        acceptor = Thread.new { loop { accepted << silent.accept } }
        configure(endpoint: "http://127.0.0.1:#{silent.addr[1]}", http_read_timeout: 1)

        error = failure_for("bucket")

        expect(error).to be_a(Seahorse::Client::NetworkingError)
        expect(error.original_error).to be_a(Net::ReadTimeout)
        expect(code_for(error)).to eq(:timeout)
        expect(result_for("bucket")).to eq([false, { error_code: :timeout }])
      ensure
        acceptor&.kill&.join
        accepted&.each(&:close)
      end
    end
  end

  if %w[S3_TEST_ENDPOINT S3_TEST_ACCESS_KEY S3_TEST_SECRET_KEY S3_TEST_BUCKET].any? { |name| ENV[name].to_s.empty? }
    it "needs S3_TEST_ENDPOINT, S3_TEST_ACCESS_KEY, S3_TEST_SECRET_KEY and S3_TEST_BUCKET" do
      raise "the S3_TEST_* variables must be set in CI" if ENV["CI"]

      skip "start MinIO and set the S3_TEST_* variables (see the top of this file) to run the real-server examples"
    end
  else
    context "with the server" do
      before { configure(endpoint: endpoint, credentials: Aws::Credentials.new(access_key, secret_key)) }

      it "is healthy and publishes no code, and leaves no probe object behind" do
        expect(result_for(bucket)).to eq([true, {}])
        expect(Aws::S3::Client.new.list_objects_v2(bucket: bucket, prefix: "rack-healthcheck/").contents).to be_empty
      end

      it "reports a missing bucket as misconfigured" do
        missing = "no-such-bucket-#{SecureRandom.hex(4)}"
        error = failure_for(missing)

        expect(error).to be_a(Aws::S3::Errors::NoSuchBucket)
        expect(code_for(error)).to eq(:misconfigured)
        expect(result_for(missing)).to eq([false, { error_code: :misconfigured }])
      end

      it "reports an invalid bucket name as misconfigured" do
        error = failure_for("UPPER_case")

        expect(error).to be_a(Aws::S3::Errors::InvalidBucketName)
        expect(code_for(error)).to eq(:misconfigured)
        expect(result_for("UPPER_case")).to eq([false, { error_code: :misconfigured }])
      end
    end

    context "with an application-owned client" do
      let(:client) { Aws::S3::Client.new(endpoint: endpoint, credentials: Aws::Credentials.new(access_key, secret_key)) }

      it "does not fall back to valid global credentials when the supplied client is rejected" do
        configure(endpoint: endpoint, credentials: Aws::Credentials.new(access_key, secret_key))
        expect(result_for(bucket)).to eq([true, {}])
        rejected = Aws::S3::Client.new(credentials: Aws::Credentials.new(access_key, "wrong-secret"))
        expect do
          rejected.put_object(bucket: bucket, key: "rack-healthcheck/#{SecureRandom.uuid}.txt", body: "")
        end.to raise_error(Aws::S3::Errors::SignatureDoesNotMatch)

        expect(result_for(bucket, client: rejected)).to eq([false, {}])
      end

      it "uploads and deletes through the existing client, independently of the global endpoint" do
        app_client = client
        configure(s3: { endpoint: "not an HTTP endpoint" })
        allow(app_client).to receive(:put_object).and_call_original
        allow(app_client).to receive(:delete_object).and_call_original

        expect(result_for(bucket, client: app_client)).to eq([true, {}])

        key = nil
        expect(app_client).to have_received(:put_object).once do |params|
          expect(params.fetch(:bucket)).to eq(bucket)
          key = params.fetch(:key)
          expect(key).to start_with("rack-healthcheck/")
        end
        expect(app_client.list_objects_v2(bucket: bucket, prefix: key).contents).to be_empty
        expect(app_client).to have_received(:delete_object).with(hash_including(bucket: bucket, key: key)).once
      end
    end

    context "with the server and an unsigned write" do
      it "withholds MinIO's AccessDenied response" do
        configure(endpoint: endpoint, unsigned_operations: [:put_object])

        expect(failure_for(bucket)).to be_a(Aws::S3::Errors::AccessDenied)
        expect(result_for(bucket)).to eq([false, {}])
      end
    end

    context "with the server and bad credentials" do
      before { configure(endpoint: endpoint, credentials: Aws::Credentials.new(access_key, secret_key)) }

      it "withholds the code when the access key is unknown" do
        configure(credentials: Aws::Credentials.new("unknown-#{SecureRandom.hex(4)}", secret_key))
        error = failure_for(bucket)

        expect(error).to be_a(Aws::S3::Errors::InvalidAccessKeyId)
        expect(code_for(error)).to be_nil
        expect(result_for(bucket)).to eq([false, {}])
      end

      it "withholds the code when the secret key is wrong" do
        configure(credentials: Aws::Credentials.new(access_key, "wrong-#{SecureRandom.hex(8)}"))
        error = failure_for(bucket)

        expect(error).to be_a(Aws::S3::Errors::SignatureDoesNotMatch)
        expect(code_for(error)).to be_nil
        expect(result_for(bucket)).to eq([false, {}])
      end

      it "publishes only codes from the closed set for every failure above" do
        outcomes = [result_for("no-such-bucket-#{SecureRandom.hex(4)}"), result_for("UPPER_case")]
        configure(credentials: Aws::Credentials.new(access_key, "wrong-#{SecureRandom.hex(8)}"))
        outcomes << result_for(bucket)

        published = outcomes.filter_map { |_, diagnostics| diagnostics[:error_code] }
        expect(published - allowed_codes).to be_empty
        expect(outcomes.to_s).not_to include(secret_key)
      end
    end
  end
end
