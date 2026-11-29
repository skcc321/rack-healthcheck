# frozen_string_literal: true

# Shared contract for a check's private #error_code_for hook. It calls the hook itself, not Base#check, because
# check guards the hook and would hide a typo in a keyword or an unresolvable client constant behind the default
# classification.
#
#   it_behaves_like "an error code hook", -> { described_class.new("name", config) },
#                   { Timeout::Error.new => :timeout, ArgumentError.new => nil }
RSpec.shared_examples "an error code hook" do |build_check, mapping|
  mapping.each do |error, code|
    it "maps #{error.class} to #{code.inspect} without falling back to the default" do
      expect(instance_exec(&build_check).send(:error_code_for, error)).to eq(code)
    end
  end

  it "returns only vocabulary codes or nil" do
    check = instance_exec(&build_check)
    codes = mapping.keys.map { |error| check.send(:error_code_for, error) }

    expect(codes - [nil] - Rack::Healthcheck::Checks::ErrorCode::CODES).to be_empty
  end
end
