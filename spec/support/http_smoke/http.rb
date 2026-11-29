# frozen_string_literal: true

require "json"
require "net/http"
require "socket"

module HTTPSmoke
  module HTTP
    # A loopback upstream that answers every request with one fixed response.
    def self.with_upstream(reply)
      server = TCPServer.new("127.0.0.1", 0)
      worker = Thread.new { serve(server, reply) }
      yield "http://127.0.0.1:#{server.addr[1]}/private-path?key=raw-query"
    ensure
      server&.close
      worker&.join(2)
    end

    def self.serve(server, reply)
      loop do
        client = server.accept
        client.gets("\r\n\r\n")
        client.write(reply)
        client.close
      end
    rescue IOError, Errno::EBADF
      nil
    end

    def self.connect(port, &)
      http = Net::HTTP.new("127.0.0.1", port, nil)
      http.open_timeout = 1
      http.read_timeout = 2
      http.write_timeout = 1
      http.max_retries = 0
      http.start(&)
    end

    def self.response(response)
      [response.code, response.content_type, response.body]
    end
  end
end
