# frozen_string_literal: true

require "rack/healthcheck/checks/base"
require "rack/healthcheck/type"
require "securerandom"
require "tempfile"

module Rack
  module Healthcheck
    module Checks
      class S3 < Base
        # Invalid bucket, client, region or endpoint detected before a request is sent.
        class ConfigurationError < StandardError; end
        private_constant :ConfigurationError

        attr_reader :config

        # @param name [String]
        # @param config [Hash<Symbol,String>] Hash with configs
        # @param optional [Boolean] Flag used to inform if this service is optional
        # @example
        # name = s3
        # config = {
        #   :bucket
        # }
        def initialize(name, config = {})
          super(name, Rack::Healthcheck::Type::STORAGE, config[:optional], config[:url])
          @config = config
        end

        private

        def check
          super do
            # Loaded here, not at file load: a missing gem is then a LoadError (misconfigured), not a NameError.
            require "aws-sdk-s3"
            object = build_object
            Tempfile.create("rack-healthcheck") { |file| object.upload_file(file) }
            object.delete
          end
        end

        def build_object
          raise ConfigurationError, "bucket is not configured" if config[:bucket].to_s.strip.empty?

          resource.bucket(config[:bucket]).object("rack-healthcheck/#{SecureRandom.uuid}.txt")
        end

        def resource
          case client = config[:client]
          when nil then default_resource
          when ::Aws::S3::Client then ::Aws::S3::Resource.new(client: client)
          else raise ConfigurationError, "client must be an Aws::S3::Client"
          end
        end

        def default_resource
          validate_endpoint!
          ::Aws::S3::Resource.new
        rescue ::Aws::Errors::MissingRegionError, ::Aws::Errors::InvalidRegionError => e
          raise ConfigurationError, e.message
        end

        # Do not classify generic SDK argument/URI errors: they can come from credentials or the environment.
        def validate_endpoint!
          endpoint = configured_endpoint
          return if endpoint.nil? || http_url?(endpoint)

          raise ConfigurationError, "endpoint is not an http(s) URL"
        end

        # The SDK reads Aws.config[:s3] before the global Aws.config.
        def configured_endpoint
          s3 = ::Aws.config[:s3].is_a?(Hash) ? ::Aws.config[:s3] : {}
          s3.key?(:endpoint) ? s3[:endpoint] : ::Aws.config[:endpoint]
        end

        def http_url?(endpoint)
          uri = URI.parse(endpoint.to_s)
          uri.is_a?(URI::HTTP) && !uri.host.to_s.empty?
        rescue URI::InvalidURIError
          false
        end

        def error_code_for(error)
          return if cause_chain(error).any? { |link| withheld_response?(link) }

          code = classify_error(error,
                                connection_error: [::Seahorse::Client::NetworkingError, ::Net::HTTPBadResponse],
                                misconfigured: [ConfigurationError, ::Aws::S3::Errors::NoSuchBucket,
                                                ::Aws::S3::Errors::InvalidBucketName],
                                withhold: [::Aws::Errors::MissingCredentialsError,
                                           ::Aws::Sigv4::Errors::MissingCredentialsError,
                                           ::Aws::Errors::NoSuchProfileError,
                                           ::Aws::Errors::InvalidProcessCredentialsPayload,
                                           ::Aws::Errors::InvalidSSOCredentials])
          code == :connection_error && timed_out?(error) ? :timeout : code
        end

        # A CONNECT rejection can live in #original_error, not #cause. A status alone never gets a code.
        # The SDK can infer an error class from the response body. Do not accept a bucket error from
        # a rejected login, permission, throttling or server error response with an inconsistent body.
        def withheld_response?(error)
          error = error.original_error if error.is_a?(::Seahorse::Client::NetworkingError)
          return true if error.is_a?(::Net::HTTPExceptions) || truncated_body?(error)

          return false unless error.is_a?(::Aws::Errors::ServiceError)

          status = error.context&.http_response&.status_code
          !bucket_error_response?(error, status)
        end

        # Seahorse can discard the status when the response body is incomplete. The same error can
        # represent a truncated 2xx, 403 or 5xx; do not guess which one it was.
        def truncated_body?(error)
          defined?(::Seahorse::Client::NetHttp::Handler::TruncatedBodyError) &&
            error.is_a?(::Seahorse::Client::NetHttp::Handler::TruncatedBodyError)
        end

        def bucket_error_response?(error, status)
          case error
          when ::Aws::S3::Errors::NoSuchBucket then status == 404
          when ::Aws::S3::Errors::InvalidBucketName then status == 400
          else false
          end
        end

        # Seahorse::Client::NetworkingError keeps the socket error in #original_error and sets no #cause, so the
        # cause walk cannot tell a timeout from a refused connection; ask the original error instead. Go through the
        # cause chain from the root outwards, as ErrorCode.classify does; the first networking error, bad HTTP response
        # or recognised socket error decides.
        def timed_out?(error)
          cause_chain(error).reverse_each do |link|
            decision = timeout_decision(link)
            return decision unless decision.nil?
          end
          false
        end

        # true or false when the link settles the question, nil when it says nothing about it.
        def timeout_decision(link)
          return classify_error(link.original_error) == :timeout if link.is_a?(::Seahorse::Client::NetworkingError)
          return false if link.is_a?(::Net::HTTPBadResponse)

          code = classify_error(link)
          code == :timeout if %i[timeout connection_error].include?(code)
        end

        def cause_chain(error)
          links = []
          while error.is_a?(Exception) && links.size < ErrorCode::CHAIN_LIMIT && links.none? { |seen| seen.equal?(error) }
            links << error
            error = error.cause
          end
          links
        end
      end
    end
  end
end
