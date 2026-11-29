# frozen_string_literal: true

require "socket"

# A loopback server that answers every RESP command with the given error line, enough to make redis-rb fail the
# way it does against a real server that rejects the credentials.
module FakeRedisServer
  def with_redis_server_replying(error_line)
    server = TCPServer.new("127.0.0.1", 0)
    acceptor = Thread.new { accept_forever(server, error_line) }
    yield server.addr[1]
  ensure
    server&.close
    acceptor&.join(1)
  end

  private

  def accept_forever(server, error_line)
    loop { Thread.new(server.accept) { |socket| answer(socket, error_line) } }
  rescue IOError, SystemCallError
    nil
  end

  def answer(socket, error_line)
    while (line = socket.gets)
      next unless line.start_with?("*")

      line[1..].to_i.times { 2.times { socket.gets } }
      socket.write("#{error_line}\r\n")
    end
  rescue IOError, SystemCallError
    nil
  ensure
    socket.close unless socket.closed?
  end
end
