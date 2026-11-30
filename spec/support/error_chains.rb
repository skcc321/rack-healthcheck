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

    begin
      raise inner
    rescue StandardError
      begin
        raise error
      rescue StandardError => e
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
