# frozen_string_literal: true

require "geocoder"
require "geocoder/lookups/nominatim"

# Geocoder 1.8.7 made HTTPS the default (use_https: true) and Nominatim HTTPS-only. The Geocoder specs run the check
# against plain-HTTP loopback servers, so each example sets use_https: false and lets Nominatim follow that setting.
# Test support only: the check itself passes the configured lookups to Geocoder unchanged.
RSpec.shared_context "with plain-HTTP Geocoder loopback" do
  around do |example|
    use_https = Geocoder.config.use_https
    Geocoder.configure(use_https: false)
    example.run
  ensure
    Geocoder.configure(use_https: use_https)
  end

  before do
    allow_any_instance_of(Geocoder::Lookup::Nominatim).to receive(:supported_protocols).and_return(%i[http https])
  end
end
