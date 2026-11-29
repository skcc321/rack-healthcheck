# frozen_string_literal: true

require "spec_helper"
require "logger"
require "rack/lint"
require "rack/mock"

RSpec.describe "Server-side healthcheck diagnostics" do
  let(:configuration) { Rack::Healthcheck::Configuration.new }
  let(:middleware) { Rack::Healthcheck::Middleware.new(->(_env) { [404, {}, []] }) }
  let(:client) { Rack::MockRequest.new(Rack::Lint.new(middleware)) }
  let(:messages) { [] }
  let(:logger) { Logger.new(errors) }
  let(:authorization) { "Basic #{['monitor:synthetic-monitor-secret'].pack('m0')}" }
  let(:errors) { StringIO.new }

  before do
    stub_const("Rack::Healthcheck::DiagnosticReporter::DIAGNOSTIC_WAIT", 5)
    allow(Rack::Healthcheck).to receive(:configuration).and_return(configuration)
    configuration.basic_auth = { credentials: "monitor:synthetic-monitor-secret" }
    allow(logger).to receive(:warn) { |message| messages << message }
  end

  def request(sink = logger)
    client.get("/healthcheck/complete", "rack.logger" => sink, "rack.errors" => errors,
                                        "HTTP_AUTHORIZATION" => authorization,
                                        "HTTP_X_TRACE_TOKEN" => "synthetic-request-token")
  end

  def fail_with_secrets(error_class)
    raise IOError, "synthetic-cause-token"
  rescue IOError
    raise error_class, "postgres://user:synthetic-dsn-password@example.test/db?token=synthetic-query-token",
          ["synthetic-backtrace-token:1"]
  end

  def failing_worker(error_class)
    double.tap { |check| allow(check).to receive(:run) { fail_with_secrets(error_class) } }
  end

  def expect_generic_error(response)
    expect([response.status, response["content-type"], response["cache-control"], response.body])
      .to eq([500, "text/plain", "no-store", "Internal Server Error"])
  end

  it "logs each failed worker exactly once without printing its exception to stderr" do
    process_default = Thread.report_on_exception
    configuration.checks = [failing_worker(IOError), failing_worker(Net::ReadTimeout), failing_worker(NotImplementedError)]

    expect { expect_generic_error(request) }.not_to output.to_stderr_from_any_process

    expect(messages).to contain_exactly("rack-healthcheck failure=worker_error check=1",
                                        "rack-healthcheck failure=worker_timeout check=2",
                                        "rack-healthcheck failure=worker_error check=3")
    expect(errors.string).to be_empty
    expect(Thread.report_on_exception).to eq(process_default)
  end

  it "logs a report-generation failure without attributing it to a check" do
    check = double(run: nil, keep_in_pool?: true)
    allow(check).to receive(:to_hash) { fail_with_secrets(NotImplementedError) }
    configuration.checks = [check]

    expect { expect_generic_error(request) }.not_to output.to_stderr_from_any_process

    expect(messages).to eq(["rack-healthcheck failure=report_error"])
    expect(errors.string).to be_empty
  end

  it "logs a report serialization failure to rack.errors if no logger is available" do
    configuration.app_version = "synthetic-invalid-version-token\xFF"

    expect { expect_generic_error(request(nil)) }.not_to output.to_stderr_from_any_process

    expect(errors.string).to eq("rack-healthcheck failure=report_error\n")
  end

  [IOError, Timeout::Error, NotImplementedError].each do |error_class|
    it "still returns the generic response if the logger raises #{error_class}" do
      configuration.checks = [failing_worker(IOError)]
      allow(logger).to receive(:warn) do |message|
        messages << message
        fail_with_secrets(error_class)
      end

      expect { expect_generic_error(request) }.not_to output.to_stderr_from_any_process

      expect(messages).to eq(["rack-healthcheck failure=worker_error check=1"])
      expect(errors.string).to be_empty
    end
  end

  it "does not let an exception outside StandardError escape the diagnostic writer" do
    configuration.checks = [failing_worker(IOError)]
    allow(logger).to receive(:warn) { fail_with_secrets(SecurityError) }

    expect { expect_generic_error(request) }.not_to output.to_stderr_from_any_process

    expect(logger).to have_received(:warn).with("rack-healthcheck failure=worker_error check=1").once
  end

  it "propagates an asynchronous host deadline delivered while the logger is active" do
    configuration.checks = [failing_worker(IOError)]
    logging = Queue.new
    release = Queue.new
    allow(logger).to receive(:warn) do
      logging << Thread.current
      raise "test gate timed out" unless release.pop(timeout: 5)
    end

    expect do
      thread = Thread.new do
        Thread.current.report_on_exception = false
        request
      end
      writer = logging.pop(timeout: 5)
      expect(writer).not_to be_nil
      thread.raise(Timeout::Error, "host request deadline")
      expect { thread.join(1) }.to raise_error(Timeout::Error, "host request deadline")
    ensure
      release << true
      writer&.join(5)
      begin
        thread&.join(5)
      rescue Timeout::Error
        # The request deadline is asserted above.
      end
    end.not_to output.to_stderr_from_any_process
  end

  it "logs required and optional check failures without changing the detailed response" do
    check_class = Class.new(Rack::Healthcheck::Checks::Base) do
      private

      def check
        super { raise IOError, "synthetic-ordinary-probe-token" }
      end
    end
    dsn = "https://user:synthetic-password@example.test/?token=synthetic-url-token"
    optional = check_class.new("optional", "CACHE", true, dsn)
    required = check_class.new("required", "CACHE", false, dsn)
    configuration.checks = [optional, required]

    expect do
      response = request
      expect(response.status).to eq(503)
      expect(JSON.parse(response.body).fetch("checks")).to contain_exactly(
        a_hash_including("name" => "optional", "status" => false, "optional" => true),
        a_hash_including("name" => "required", "status" => false, "optional" => false)
      )
    end.not_to output.to_stderr_from_any_process

    expect(messages).to eq(["rack-healthcheck failure=check_failed check=1", "rack-healthcheck failure=check_failed check=2"])
    expect(errors.string).to be_empty
  end

  it "skips warnings while a writer is blocked and resumes after it finishes" do
    stub_const("Rack::Healthcheck::DiagnosticReporter::DIAGNOSTIC_WAIT", 0.1)
    configuration.checks = [failing_worker(IOError)]
    started = Queue.new
    released = Queue.new
    allow(logger).to receive(:warn) do |message|
      messages << message
      if messages.size == 1
        started << Thread.current
        raise "test gate timed out" unless released.pop(timeout: 5)
      end
    end

    caller_thread = Thread.new { request }
    writer = started.pop(timeout: 5) || raise("diagnostic writer did not start")
    expect_generic_error(caller_thread.join(1)&.value)
    expect_generic_error(request)
    expect(messages).to eq(["rack-healthcheck failure=worker_error check=1"])

    released << true
    expect(writer.join(5)).not_to be_nil
    stub_const("Rack::Healthcheck::DiagnosticReporter::DIAGNOSTIC_WAIT", 5)
    expect_generic_error(request)
    expect(messages).to eq(["rack-healthcheck failure=worker_error check=1"] * 2)
  ensure
    released << true << true
    writer&.join(5)
    caller_thread&.join(5)
  end

  it "does not retry to stderr when rack.errors itself raises" do
    configuration.checks = [failing_worker(IOError)]
    allow(errors).to receive(:puts) { fail_with_secrets(IOError) }

    expect { expect_generic_error(request(nil)) }.not_to output.to_stderr_from_any_process

    expect(errors).to have_received(:puts).with("rack-healthcheck failure=worker_error check=1").once
  end
end
