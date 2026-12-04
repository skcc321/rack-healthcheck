# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"

module Rack
  module Healthcheck
    module Checks
      class Geocoder < Base
        QUERY = "Kyiv, Ukraine"
        IP_QUERY = "8.8.8.8"

        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol,Object>] Hash with configs
        # @example
        # name = Geocoder
        # config = {
        #   lookup: :nominatim,    # Symbol, Array of Symbols, or omitted for Geocoder's default lookup
        #   ip_lookup: :ipinfo_io, # optional: also probe these IP lookups (not probed when omitted)
        #   optional: false
        # }
        def initialize(name, config = {})
          super(name, Rack::Healthcheck::Type::EXTERNAL_SERVICE, config[:optional], config[:url])
          @config = config
        end

        # Raised after every probe has run, naming the failing lookups. Its cause is the first underlying failure and
        # `errors` lists all of them, see error_code_for.
        class ProbeFailed < StandardError
          attr_reader :errors

          def initialize(message, errors)
            super(message)
            @errors = errors
          end
        end
        private_constant :ProbeFailed

        private

        def check
          super do
            # Loaded here, not at file load: a missing gem is then a LoadError (misconfigured), not a NameError.
            require "geocoder"
            failures = probes.filter_map { |name, query| probe(name, query) }
            next if failures.empty?

            errors = failures.map(&:last)
            raise ProbeFailed.new(failures.map { |name, error| "#{name || 'default'}: #{error.class}" }.join("; "), errors),
                  cause: errors.first
          end
        end

        # Each lookup is probed through Geocoder's real request pipeline (proxy, headers, API key, SSL),
        # on a private instance whose configuration raises instead of swallowing failures.
        def probe(name, query)
          strict_lookup(lookup_for(name, query)).search(query, lookup_options(name, query))
          nil
        rescue StandardError, LoadError => e
          # Reported as the lookup name and the exception class only: messages and URLs can contain API keys.
          [name, e]
        end

        # Geocoder checks the API key of the lookup its Query resolves to, and a bare query resolves to the global
        # default, so name the lookup explicitly (IP queries resolve through ip_lookup instead).
        def lookup_options(name, query)
          return {} unless name

          query == IP_QUERY ? { ip_lookup: name } : { lookup: name }
        end

        def probes
          streets = Array(config[:lookup])
          streets = [nil] if streets.empty?
          streets.map { |name| [name, QUERY] } + Array(config[:ip_lookup]).map { |name| [name, IP_QUERY] }
        end

        # nil means "whatever Geocoder would pick for this query" (Geocoder.configure(lookup: ...)).
        def lookup_for(name, query)
          return ::Geocoder::Lookup.get(name) if name

          ::Geocoder::Query.new(query).lookup
        end

        # A fresh instance (no shared cache or state) with failures raised instead of logged. Only this
        # instance is affected; Geocoder.configuration is never written, so other threads are unaffected.
        def strict_lookup(shared)
          strict = shared.class.new
          strict.define_singleton_method(:configuration) do
            super().merge(always_raise: :all, cache: nil)
          end
          strict.singleton_class.send(:private, :configuration)
          strict.extend(StrictResponse)
          strict
        end

        # Geocoder itself raises only for 400/401/402/429/503. Other failing statuses (403, 500, 502, ...) would reach
        # the body parser and could pass as an empty or valid result, so they are raised here. A denied request stays
        # withheld; any other server error is an outage.
        module StrictResponse
          private

          def check_response_for_errors!(response)
            super
            code = response.code.to_i
            raise ::Geocoder::RequestDenied, "HTTP #{code}" if code == 403
            raise ::Geocoder::ServiceUnavailable, "HTTP #{code}" if code >= 500
          end

          # Net::HTTP re-sends an idempotent GET once after a read timeout or reset; the probe must send exactly one.
          def http_client
            client = super
            Class.new do
              define_singleton_method(:start) do |host, port, opts = {}, &block|
                client.start(host, port, opts.merge(max_retries: 0), &block)
              end
            end
          end
        end
        private_constant :StrictResponse

        # Geocoder::LookupTimeout is a Timeout::Error, so the default timeout rule covers it. A rejected key or a
        # denied request (401/403) publishes no code, so a credential problem is not reported as an outage or a
        # misconfiguration. Quota (429) and unparseable answers are not recognised either.
        #
        # With several failing lookups the code is the first one's, but only when every failure is classifiable: if any
        # failure is withheld (or unknown) no code is published, so the order of the lookups never decides that.
        def error_code_for(error)
          return classify_one(error) unless error.is_a?(ProbeFailed)

          codes = error.errors.map { |failure| classify_one(failure) }
          codes.first unless codes.include?(nil)
        end

        def classify_one(error)
          classify_error(error,
                         connection_error: [::Geocoder::NetworkError, ::Geocoder::ServiceUnavailable,
                                            ::OpenSSL::SSL::SSLError],
                         misconfigured: [::Geocoder::ConfigurationError],
                         withhold: [::Geocoder::InvalidApiKey, ::Geocoder::RequestDenied])
        end
      end
    end
  end
end
