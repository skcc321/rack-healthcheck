# frozen_string_literal: true

# Builds exceptions the way client libraries raise them: each wrapper has the lower-level error as its cause.
#   chained(Redis::CannotConnectError, RedisClient::CannotConnectError, Errno::ECONNREFUSED)
# An item can also be a ready exception instance, for classes whose constructor needs arguments. The result is
# checked against the requested classes, so a fixture can never silently be something else.
module ErrorChains
  def chained(*items)
    error = items.reverse.reduce(nil) { |inner, item| wrap(build_error(item), inner) }
    expected = items.map { |item| item.is_a?(Exception) ? item.class : item }
    actual = chain_of(error)
    raise ArgumentError, "built #{actual.inspect}, expected #{expected.inspect}" unless actual == expected

    error
  end

  # A Sequel error as Sequel raises it around a driver failure: Sequel::Error#cause answers with the driver's
  # exception (wrapped_exception) first, whether or not Ruby recorded it as the cause. The result is checked like
  # #chained is, so the fixture cannot silently be something else.
  #   sequel_wrapping(Sequel::DatabaseConnectionError, PG::ConnectionBad.new("private context"))
  def sequel_wrapping(sequel_class, driver_error)
    error = build_error(sequel_class)
    error.wrapped_exception = driver_error
    expected = [sequel_class, *chain_of(driver_error)]
    actual = chain_of(error)
    raise ArgumentError, "built #{actual.inspect}, expected #{expected.inspect}" unless actual == expected

    error
  end

  def chain_of(error)
    chain = []
    while error
      chain << error.class
      error = error.cause
    end
    chain
  end

  private

  def wrap(error, inner)
    return error unless inner

    # ScriptError (LoadError) is not a StandardError, and a missing driver is one of the failures to reproduce.
    begin
      raise inner
    rescue StandardError, ScriptError
      begin
        raise error
      rescue StandardError, ScriptError => e
        e
      end
    end
  end

  def build_error(item)
    return item if item.is_a?(Exception)

    item.instance_method(:initialize).arity.zero? ? item.new : item.new("private context")
  end
end

RSpec.configure { |config| config.include ErrorChains }

# Pusher (pusher-http-ruby 2.1.x) only. Pusher::Request#send_sync re-raises httpclient and socket errors as
# Pusher::HTTPError (the original is the cause and error.original_error); everything else reaches the caller as is.
module PusherErrorChains
  # What Pusher::Request#send_sync raises for the given original error class, e.g. HTTPClient::ReceiveTimeoutError.
  def pusher_http_error(original)
    error = chained(Pusher::HTTPError, original)
    error.original_error = error.cause
    error
  end
end

RSpec.configure { |config| config.include PusherErrorChains }

# Twilio-specific fixtures (twilio-ruby 7.13). Everything Twilio-related lives in this module so it merges cleanly
# with the fixtures other checks add to this file.
module TwilioErrorChains
  # The error twilio-ruby raises for an HTTP answer that is not a success: one class for every status, with the
  # status and the API's own error code in the parsed body.
  def twilio_rest_error(status, code = status, message = "Unable to fetch page")
    body = { code: code, message: "api answer", status: status }.to_json
    Twilio::REST::RestError.new(message, Twilio::Response.new(status, body))
  end
end

RSpec.configure { |config| config.include TwilioErrorChains }
