require "json"
require "socket"

module SSHBridge
  # :nodoc:
  struct PeerStatus
    include JSON::Serializable

    getter name : String
    getter paired : Bool
    getter address : String?
    getter last_seen : Time?
    getter online : Bool
    getter state : String?
    getter since : Time?
    getter latency_ms : Float64?
    getter error : String?
    getter forwards : Array(String)
    getter route : String?
    # sshbridge version from the peer's last LAN beacon.
    getter version : String?

    def initialize(@name, @paired, @address, @last_seen, @online, @state, @since, @latency_ms, @error, @forwards = [] of String, @route = nil, @version = nil)
    end

    # The route in use, `lan` for daemons that report none while online, else `offline`.
    def reach : String
      route || (online ? "lan" : "offline")
    end
  end

  # :nodoc:
  struct Status
    include JSON::Serializable

    getter name : String
    getter version : String
    getter started_at : Time
    getter sshd : String
    getter peers : Array(PeerStatus)
    getter jobs : Array(Job)

    def initialize(@name, @version, @started_at, @sshd, @peers, @jobs)
    end
  end

  # Line-based JSON requests between the CLI and the daemon over a Unix socket.
  private module Control
    extend self

    LIMIT = 1024 * 1024

    def request(command : String, **fields) : String
      reply = UNIXSocket.open(Paths.control_socket.to_s) do |socket|
        socket.puts({cmd: command}.merge(fields).to_json)
        socket.gets
      end
      reply || raise Error.new("daemon closed the connection")
      if error = JSON.parse(reply).as_h?.try(&.["daemon_error"]?)
        raise Error.new("daemon: #{error}")
      end
      reply
    rescue ex : Socket::Error | IO::Error
      raise Error.new(Service.daemon_down(ex.message))
    end

    # Yields each line of the daemon's event stream; raises when it ends.
    def events(& : String ->) : NoReturn
      UNIXSocket.open(Paths.control_socket.to_s) do |socket|
        socket.puts({cmd: "events"}.to_json)
        while line = socket.gets
          if error = JSON.parse(line).as_h?.try(&.["daemon_error"]?)
            raise Error.new("daemon: #{error}")
          end
          yield line
        end
      end
      raise Error.new("daemon closed the connection")
    rescue ex : Socket::ConnectError
      raise Error.new(Service.daemon_down(ex.message))
    end

    # Returns whether the daemon accepts connections on its control socket.
    def ping : Bool
      UNIXSocket.open(Paths.control_socket.to_s) { |socket| socket.puts({cmd: "status"}.to_json); socket.gets }
      true
    rescue Socket::Error | IO::Error
      false
    end

    def status : Status
      Status.from_json(request("status"))
    end

    # How long interactive helpers (help, completion) wait for the daemon.
    QUICK = 250.milliseconds

    # Returns the daemon's reply to *command*, or nil when it does not answer
    # within *timeout*.
    def request?(command : String, timeout : Time::Span = QUICK) : String?
      UNIXSocket.open(Paths.control_socket.to_s) do |socket|
        socket.read_timeout = timeout
        socket.puts({cmd: command}.to_json)
        socket.gets
      end
    rescue Socket::Error | IO::Error
      nil
    end

    # Returns the daemon's status, or nil when it does not answer within *timeout*.
    def status?(timeout : Time::Span = QUICK) : Status?
      request?("status", timeout).try { |text| Status.from_json(text) }
    rescue JSON::ParseException
      nil
    end

    class Server
      @server : UNIXServer

      # *events* serves clients that ask for the event stream.
      def initialize(@path : Path, @events : Events, &@handler : String, JSON::Any -> String)
        claim
        @server = UNIXServer.new(@path.to_s)
        File.chmod(@path, 0o600)
      end

      def run : Nil
        while client = @server.accept?
          spawn serve(client)
        end
      end

      def close : Nil
        @server.close
        File.delete?(@path)
      end

      # Removes a stale socket; refuses to start next to a live daemon.
      private def claim : Nil
        return unless File.exists?(@path)
        UNIXSocket.open(@path.to_s) { }
        raise Error.new("another daemon is already running (#{@path})")
      rescue Socket::ConnectError
        File.delete?(@path)
      end

      private def serve(client : UNIXSocket) : Nil
        line = client.gets('\n', LIMIT, chomp: true)
        return unless line
        request = JSON.parse(line)
        command = request["cmd"].as_s
        return @events.serve(client) if command == "events"
        client.puts @handler.call(command, request)
      rescue ex
        client.puts({daemon_error: ex.message}.to_json) rescue nil
      ensure
        client.close
      end
    end
  end
end
