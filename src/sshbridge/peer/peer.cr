require "json"

module SSHBridge
  # :nodoc:
  class Peer
    include JSON::Serializable

    getter name : String
    getter user : String
    getter port : Int32
    property address : String
    getter host_key : String
    getter user_key : String
    getter paired_at : Time
    property tailnet : String?

    # Set by the daemon while the peer is only reachable over the tailnet.
    @[JSON::Field(ignore: true)]
    property? via_tailnet : Bool = false

    def initialize(@name, @user, @port, @address, @host_key, @user_key, @tailnet = nil, @paired_at = Time.utc)
    end

    # Returns the address ssh connects to on the current route.
    def host : String
      via_tailnet? ? (tailnet || address) : address
    end

    def host_alias : String
      "sshbridge-#{name}"
    end
  end

  # :nodoc:
  class PeerStore
    getter peers : Hash(String, Peer)

    def initialize(@peers = {} of String => Peer)
    end

    def self.load : PeerStore
      path = Paths.peers_file
      return new unless File.exists?(path)
      new(Array(Peer).from_json(File.read(path)).to_h { |peer| {peer.name, peer} })
    rescue ex : JSON::ParseException
      raise Error.new("#{Paths.peers_file}: #{ex.message}")
    end

    def save : Nil
      Files.write(Paths.peers_file, values.to_pretty_json)
    end

    def []?(name : String) : Peer?
      @peers[name]?
    end

    def fetch(name : String) : Peer
      @peers[name]? || raise Error.new("'#{name}' is not paired (paired: #{names_list}).#{Format.suggest(name, @peers.keys)} Pair first: sshbridge pair #{name}")
    end

    # Returns the peer a command acts on when none is named: the only paired
    # peer, else *configured* (`peer:` in config.yml), else the one the user
    # picks when gum can ask.
    def default(configured : String? = Config.load.peer) : String
      return fetch(configured).name if configured
      return @peers.first_key if @peers.size == 1
      raise Error.new("no paired peers; pair first: sshbridge pair") if @peers.empty?
      Prompt.pick("Which peer?", @peers.keys.sort.map { |name| Completion::Candidate.new(name) }).presence.try { |name| return name }
      raise Error.new("which peer? #{names_list} (name one, or set 'peer:' in #{Paths.config_file})")
    end

    def add(peer : Peer) : Nil
      @peers[peer.name] = peer
    end

    def delete(name : String) : Peer?
      @peers.delete(name)
    end

    def values : Array(Peer)
      @peers.values
    end

    private def names_list : String
      @peers.empty? ? "none" : @peers.keys.join(", ")
    end
  end
end
