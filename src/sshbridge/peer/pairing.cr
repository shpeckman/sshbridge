require "digest/sha256"
require "json"
require "random/secure"
require "socket"

module SSHBridge
  # :nodoc:
  #
  # What each side of a pairing tells the other about itself.
  struct Hello
    include JSON::Serializable

    getter name : String
    getter user : String
    getter port : Int32
    getter user_key : String
    getter host_key : String
    getter tailnet : String?
    getter nonce : String

    def initialize(@name, @user, @port, @user_key, @host_key, @tailnet = nil, @nonce = Random::Secure.hex(16))
    end

    def valid? : Bool
      Valid.name?(name) && Valid.user?(user) && Valid.port?(port) &&
        Valid.key?(user_key) && Valid.key?(host_key) && nonce.size == 32 &&
        (tailnet.try { |address| Tailnet.includes?(address) } != false)
    end

    def to_peer(address : String) : Peer
      Peer.new(name, user, port, address, host_key, user_key, tailnet || (address if Tailnet.includes?(address)))
    end
  end

  # :nodoc:
  #
  # Pairs two machines over TCP with a commit-reveal exchange and a short
  # authentication string both users compare. The initiator commits to its
  # hello before seeing the responder's, so a man in the middle cannot pick
  # values that reproduce the code shown on both screens.
  class Pairing
    TIMEOUT = 120.seconds
    LIMIT   = 8192
    DOMAIN  = "sshbridge-pair-v1"

    # Returns the six-digit code both sides display, formatted "123 456".
    def self.code(initiator : String, responder : String) : String
      digest = Digest::SHA256.digest("#{DOMAIN}\n#{initiator}\n#{responder}")
      value = IO::ByteFormat::BigEndian.decode(UInt32, digest[0, 4]) % 1_000_000
      digits = value.to_s.rjust(6, '0')
      "#{digits[0, 3]} #{digits[3, 3]}"
    end

    def self.commitment(hello : String) : String
      Digest::SHA256.hexdigest(hello)
    end

    # *confirm* receives the peer's name and the code; it returns whether the
    # local user approves.
    def initialize(@config : Config, &@confirm : String, String -> Bool)
    end

    # Waits for one initiator on the pairing port and returns the paired peer.
    def accept : Peer
      server = TCPServer.new("0.0.0.0", @config.pair_port)
      begin
        accepted = Channel(TCPSocket?).new
        spawn { accepted.send(server.accept?) }
        client = select
        when socket = accepted.receive
          socket
        when timeout(TIMEOUT)
          nil
        end
        raise Error.new("no pairing request within #{TIMEOUT.total_seconds.to_i}s") unless client
        respond(client)
      ensure
        server.close
      end
    rescue ex : Socket::BindError
      raise Error.new("pairing port #{@config.pair_port}/tcp: #{ex.message}")
    end

    # Pairs with the responder listening at *address*.
    def initiate(address : String) : Peer
      socket = TCPSocket.new(address, @config.pair_port, connect_timeout: 10.seconds)
      socket.read_timeout = TIMEOUT
      begin
        mine = own_hello.to_json
        send(socket, {commit: Pairing.commitment(mine)}.to_json)
        theirs = receive(socket)
        send(socket, mine)
        conclude(socket, Pairing.code(mine, theirs), theirs, address)
      ensure
        socket.close
      end
    rescue ex : Socket::ConnectError | IO::TimeoutError
      raise Error.new("#{address}:#{@config.pair_port}: #{ex.message}. Is 'sshbridge pair' running there?")
    end

    private def respond(socket : TCPSocket) : Peer
      socket.read_timeout = TIMEOUT
      address = socket.remote_address.address
      commit = JSON.parse(receive(socket))["commit"]?.try(&.as_s?) || raise Error.new("pairing: malformed commit")
      mine = own_hello.to_json
      send(socket, mine)
      theirs = receive(socket)
      raise Error.new("pairing: peer broke its commitment, aborting") unless Pairing.commitment(theirs) == commit
      conclude(socket, Pairing.code(theirs, mine), theirs, address)
    ensure
      socket.close
    end

    private def conclude(socket : TCPSocket, code : String, theirs : String, address : String) : Peer
      hello = Hello.from_json(theirs)
      raise Error.new("pairing: peer sent invalid identity") unless hello.valid?
      raise Error.new("pairing: peer uses this machine's name '#{hello.name}'") if hello.name == @config.name
      approved = @confirm.call(hello.name, code)
      delivered = deliver(socket, {confirm: approved}.to_json)
      raise Error.new("pairing rejected here") unless approved
      raise Error.new("pairing rejected by #{hello.name}") unless delivered && remote_approved?(socket)
      peer = hello.to_peer(address)
      Registry.add(peer)
      peer
    rescue ex : JSON::ParseException
      raise Error.new("pairing: malformed message (#{ex.message})")
    end

    private def own_hello : Hello
      Hello.new(@config.name, Paths.username, @config.ssh_port,
        SSH.identity("sshbridge@#{@config.name}"), SSH.host_key, Tailnet.address)
    end

    private def send(socket : TCPSocket, line : String) : Nil
      socket.puts(line)
      socket.flush
    end

    # Returns false when the peer already hung up, which only happens after it
    # rejected the code.
    private def deliver(socket : TCPSocket, line : String) : Bool
      send(socket, line)
      true
    rescue IO::Error
      false
    end

    # A hang-up instead of an answer counts as a rejection.
    private def remote_approved?(socket : TCPSocket) : Bool
      line = socket.gets('\n', LIMIT, chomp: true)
      !line.nil? && JSON.parse(line)["confirm"]?.try(&.as_bool?) == true
    rescue IO::Error
      false
    end

    private def receive(socket : TCPSocket) : String
      socket.gets('\n', LIMIT, chomp: true) || raise Error.new("pairing: peer disconnected")
    end
  end
end
