require "json"
require "socket"

module SSHBridge
  # :nodoc:
  #
  # Broadcast announcement of a daemon. Beacons are unauthenticated: a spoofed
  # one can only redirect a peer's address, and the pinned host key then makes
  # the connection fail instead of reaching the impostor.
  struct Beacon
    include JSON::Serializable

    PROTOCOL = 1

    getter v : Int32 = PROTOCOL
    getter id : String
    getter name : String
    getter user : String
    getter port : Int32
    # Absent in beacons from daemons older than 0.1.12.
    getter version : String? = nil

    def initialize(@id, @name, @user, @port, @version = nil)
    end

    def self.parse?(data : String) : Beacon?
      beacon = from_json(data)
      beacon if beacon.valid?
    rescue JSON::ParseException
      nil
    end

    def valid? : Bool
      v == PROTOCOL && id.size <= 32 && Valid.name?(name) && Valid.user?(user) && Valid.port?(port) &&
        (version.nil? || Update.release?(version.to_s))
    end
  end

  private class Discovery
    MAX_DATAGRAM = 2048

    @last_error : String?

    def initialize(@config : Config, @beacon : Beacon, &@sighted : Beacon, String ->)
      @socket = Discovery.open(@config.discovery_port)
    end

    protected def self.open(port : Int32) : UDPSocket
      socket = UDPSocket.new(Socket::Family::INET)
      socket.reuse_address = true
      socket.bind("0.0.0.0", port)
      socket.broadcast = true
      socket
    rescue ex : Socket::Error
      raise Error.new("discovery port #{port}/udp: #{ex.message}")
    end

    def start : Nil
      spawn announce
      spawn listen
    end

    def close : Nil
      @socket.close
    end

    private def announce : Nil
      target = Socket::IPAddress.new("255.255.255.255", @config.discovery_port)
      message = @beacon.to_json
      until @socket.closed?
        begin
          @socket.send(message, to: target)
          @last_error = nil
        rescue ex : Socket::Error | IO::Error
          report(ex.message.to_s)
        end
        sleep @config.announce_interval.seconds
      end
    end

    private def listen : Nil
      loop do
        data, sender = @socket.receive(MAX_DATAGRAM)
        next unless beacon = Beacon.parse?(data)
        next if beacon.id == @beacon.id
        @sighted.call(beacon, sender.address)
      end
    rescue IO::Error
      # socket closed on shutdown
    end

    private def report(message : String) : Nil
      Log.warn { "announce: #{message}" } unless message == @last_error
      @last_error = message
    end
  end
end
