# frozen_string_literal: true

require "spec_helper"

describe Rack::Healthcheck::Checks::Base do
  let(:probe_class) do
    Class.new(described_class) do
      def initialize = super("probe", "CACHE", false, nil)

      def run_with(&) = check(&)

      def error_code_for(error) = error.is_a?(ArgumentError) ? :misconfigured : super
    end
  end
  let(:probe) { probe_class.new }

  it_behaves_like "an error code hook",
                  -> { probe_class.new },
                  { Timeout::Error.new => :timeout, Errno::ECONNREFUSED.new => :connection_error,
                    ArgumentError.new => :misconfigured, RuntimeError.new => nil }

  it "exposes a hook typo to the shared example instead of hiding it" do
    typo = Class.new(probe_class) { def error_code_for(error) = classify_error(error, connection_errors: [IOError]) }.new

    expect { typo.send(:error_code_for, IOError.new) }.to raise_error(ArgumentError, /connection_errors/)
    typo.run_with { raise IOError, "x" }
    expect(typo.public_diagnostics).to eq({ error_code: :connection_error })
  end

  it "offers nothing before a run" do
    expect(probe.public_diagnostics).to eq({})
  end

  it "records the code of a recognised failure" do
    probe.run_with { raise Errno::ECONNREFUSED, "private" }

    expect([probe.status, probe.public_diagnostics]).to eq([false, { error_code: :connection_error }])
  end

  it "lets a check add its own meaning" do
    probe.run_with { raise ArgumentError, "bad option" }

    expect(probe.public_diagnostics).to eq({ error_code: :misconfigured })
  end

  it "records nothing for an unrecognised failure" do
    probe.run_with { raise "boom" }

    expect([probe.status, probe.public_diagnostics]).to eq([false, {}])
  end

  it "clears the code after a later success" do
    probe.run_with { raise Net::ReadTimeout }
    probe.run_with { nil }

    expect([probe.status, probe.public_diagnostics]).to eq([true, {}])
  end

  it "contains a LoadError such as a missing database adapter" do
    probe.run_with { raise LoadError, "cannot load such file -- pg\nsecond line" }

    expect([probe.status, probe.details, probe.public_diagnostics])
      .to eq([false, "cannot load such file -- pg", { error_code: :misconfigured }])
  end

  it "keeps the failure when the classification itself raises" do
    broken = Class.new(probe_class) { def error_code_for(_error) = raise("classifier bug") }.new
    broken.run_with { nil }
    broken.run_with { raise Errno::ECONNREFUSED, "private" }

    expect([broken.status, broken.details, broken.public_diagnostics])
      .to eq([false, "Connection refused - private", { error_code: :connection_error }])
  end

  it "still reports misconfigured when the check's own hook cannot resolve its client constant" do
    hooked = Class.new(probe_class) { def error_code_for(_error) = classify_error(nil, timeout: [Missing::ClientTimeout]) }.new
    hooked.run_with { raise LoadError, "cannot load such file -- missing_client" }

    expect(hooked.public_diagnostics).to eq({ error_code: :misconfigured })
  end

  it "survives a hook that raises LoadError" do
    hooked = Class.new(probe_class) { def error_code_for(_error) = raise(LoadError, "autoload failed") }.new
    hooked.run_with { raise Errno::ECONNREFUSED, "private" }

    expect(hooked.public_diagnostics).to eq({ error_code: :connection_error })
  end

  it "does not report a local file error as a connection error" do
    probe.run_with { raise Errno::ENOENT, "private" }

    expect(probe.public_diagnostics).to eq({})
  end

  it "still lets NotImplementedError through" do
    expect { probe.run_with { raise NotImplementedError, "x" } }.to raise_error(NotImplementedError)
  end
end
