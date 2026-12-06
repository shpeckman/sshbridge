require "json"
require "socket"

module SSHBridge::Input
  # :nodoc:
  #
  # Line-delimited JSON between the CLI and the daemon over a Unix socket.
  module Control
    LIMIT = 1 << 20

    # Raised when the daemon's socket does not answer.
    class Down < Error
    end

    def self.request(fields : Hash(String, String), timeout : Time::Span = 5.seconds) : JSON::Any
      socket = begin
        UNIXSocket.new(Paths.socket.to_s)
      rescue ex : Socket::ConnectError | Socket::Error | File::Error
        raise Down.new(ex.message)
      end
      socket.read_timeout = timeout
      socket.puts(fields.to_json)
      line = socket.gets('\n', LIMIT, chomp: true) || raise Down.new("connection closed")
      reply = JSON.parse(line)
      if error = reply["error"]?
        raise Error.new(error.as_s)
      end
      reply
    rescue ex : IO::TimeoutError
      raise Error.new("daemon did not answer within #{timeout.total_seconds.to_i} s")
    ensure
      socket.try(&.close)
    end

    def self.alive? : Bool
      request({"cmd" => "ping"}, 1.second)
      true
    rescue Error
      false
    end

    class Server
      def initialize(@path : Path, &@handler : JSON::Any -> String)
        Dir.mkdir_p(@path.parent, 0o700)
        if File.exists?(@path)
          raise Error.new("daemon already running (#{@path})") if Control.alive?
          File.delete(@path)
        end
        @server = UNIXServer.new(@path.to_s)
        File.chmod(@path, 0o600)
      end

      def run : Nil
        while client = @server.accept?
          spawn serve(client)
        end
      end

      private def serve(client : UNIXSocket) : Nil
        while line = client.gets('\n', LIMIT, chomp: true)
          reply = begin
            @handler.call(JSON.parse(line))
          rescue JSON::ParseException
            {error: "invalid request"}.to_json
          end
          client.puts(reply)
        end
      rescue IO::Error
      ensure
        client.close
      end
    end
  end
end
