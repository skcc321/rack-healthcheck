# frozen_string_literal: true

require "spec_helper"
require "rack/healthcheck/type"
require "aws-sdk-s3"

# Error chains built the way aws-sdk-s3 and Seahorse raise them (see spec/support/error_chains.rb), run through the
# whole check so the published [status, diagnostics] is what is asserted, not only the private hook.
describe Rack::Healthcheck::Checks::S3, "error chains" do
  let(:allowed_codes) { %i[timeout connection_error misconfigured] }
  let(:secret) { "secret-bucket-and-key-material" }

  # Seahorse keeps the socket error in #original_error and sets no #cause.
  def networking(original)
    Seahorse::Client::NetworkingError.new(original.new(secret), secret)
  end

  def s3_error(klass, status: 403)
    context = Seahorse::Client::RequestContext.new
    context.http_response.signal_headers(status, {})
    klass.new(context, secret)
  end

  def publish(error)
    object = double(delete: true)
    allow(object).to receive(:upload_file).and_raise(error)
    stub_const("Aws::S3::Resource", double(new: double(bucket: double(object: object))))
    check = described_class.new("name", bucket: "bucket")
    check.run
    [check.status, check.public_diagnostics]
  end

  # label => [chain items outermost first, expected diagnostics]
  scenarios = {
    "NoSuchBucket" => [[-> { s3_error(Aws::S3::Errors::NoSuchBucket, status: 404) }], { error_code: :misconfigured }],
    "NoSuchBucket under a wrapper" => [[RuntimeError, -> { s3_error(Aws::S3::Errors::NoSuchBucket, status: 404) }],
                                       { error_code: :misconfigured }],
    "NoSuchBucket two wrappers deep" => [
      [StandardError, ArgumentError, -> { s3_error(Aws::S3::Errors::NoSuchBucket, status: 404) }], { error_code: :misconfigured }
    ],
    "AccessDenied" => [[-> { s3_error(Aws::S3::Errors::AccessDenied) }], {}],
    "AccessDenied under a wrapper" => [[RuntimeError, -> { s3_error(Aws::S3::Errors::AccessDenied) }], {}],
    "AccessDenied under a connection error" => [[-> { networking(Errno::ECONNREFUSED) },
                                                 -> { s3_error(Aws::S3::Errors::AccessDenied) }], {}],
    "read timeout" => [[-> { networking(Net::ReadTimeout) }], { error_code: :timeout }],
    "open timeout" => [[-> { networking(Net::OpenTimeout) }], { error_code: :timeout }],
    "timeout under a wrapper" => [[RuntimeError, -> { networking(Net::ReadTimeout) }], { error_code: :timeout }],
    "timeout two wrappers deep" => [[StandardError, ArgumentError, -> { networking(Net::OpenTimeout) }],
                                    { error_code: :timeout }],
    "refused connection" => [[-> { networking(Errno::ECONNREFUSED) }], { error_code: :connection_error }],
    "dropped connection" => [[-> { networking(Errno::ECONNRESET) }], { error_code: :connection_error }],
    "unresolvable host" => [[-> { networking(Socket::ResolutionError) }], { error_code: :connection_error }],
    "TLS failure" => [[-> { networking(OpenSSL::SSL::SSLError) }], { error_code: :connection_error }],
    "refused connection under a wrapper" => [[RuntimeError, -> { networking(Errno::ECONNREFUSED) }],
                                             { error_code: :connection_error }],
    "unknown error" => [[RuntimeError], {}],
    "unknown error with a known one only as its cause" => [[RuntimeError, Errno::ECONNREFUSED],
                                                           { error_code: :connection_error }],
    "unknown error over an unmapped one" => [[RuntimeError, ArgumentError], {}],
    "timeout whose cause is a refused connection" => [[-> { networking(Net::ReadTimeout) }, Errno::ECONNREFUSED],
                                                      { error_code: :connection_error }],
    "timeout whose cause is a refused connection inside a networking error" => [
      [-> { networking(Net::ReadTimeout) }, -> { networking(Errno::ECONNREFUSED) }], { error_code: :connection_error }
    ],
    "refused connection whose cause is a timeout inside a networking error" => [
      [-> { networking(Errno::ECONNREFUSED) }, -> { networking(Net::ReadTimeout) }], { error_code: :timeout }
    ],
    "timeout whose cause is a TLS failure inside a networking error" => [
      [-> { networking(Net::ReadTimeout) }, -> { networking(OpenSSL::SSL::SSLError) }], { error_code: :connection_error }
    ],
    "timeout whose cause is a bad HTTP response" => [[-> { networking(Net::ReadTimeout) }, Net::HTTPBadResponse],
                                                     { error_code: :connection_error }],
    "clock skew under a connection error" => [[-> { networking(Errno::ECONNREFUSED) },
                                               -> { s3_error(Aws::S3::Errors::RequestTimeTooSkewed) }], {}],
    "Forbidden under a connection error" => [[-> { networking(Errno::ECONNREFUSED) },
                                              -> { s3_error(Aws::S3::Errors::Forbidden) }], {}],
    "S3 5xx below a network wrapper" => [[-> { networking(Errno::ECONNREFUSED) },
                                          -> { s3_error(Aws::S3::Errors::InternalError, status: 500) }], {}],
    "CONNECT failure below a network wrapper" => [[-> { networking(Errno::ECONNREFUSED) },
                                                   -> { Net::HTTPClientException.new(secret, nil) }], {}],
    "S3 service error without a mapping" => [[-> { s3_error(Aws::S3::Errors::InternalError, status: 500) }], {}]
  }

  scenarios.each do |label, (items, expected)|
    context "with #{label}" do
      let(:error) { chained(*items.map { |item| item.is_a?(Proc) ? instance_exec(&item) : item }) }

      it "publishes #{expected.inspect}" do
        expect(publish(error)).to eq([false, expected])
      end

      it "publishes only allowed codes and leaks no raw message" do
        status, diagnostics = publish(error)

        expect(status).to be(false)
        expect(allowed_codes + [nil]).to include(diagnostics[:error_code])
        expect(diagnostics.keys - [:error_code]).to be_empty
        expect(diagnostics.to_s).not_to include(secret)
        expect(diagnostics.to_s).not_to include("Seahorse", "Aws::")
      end
    end
  end
end
