require "yaml"

module SSHBridge
  # :nodoc:
  #
  # A port forward from `config.yml`, carried by the peer's master connection.
  # *port* is the listening port: on this machine for `local` and `socks`, on
  # the peer for `remote`. *to* is the destination port on the other side
  # (default: *port*). Listeners bind to 127.0.0.1 only.
  struct Forward
    include YAML::Serializable

    enum Kind
      Local
      Remote
      Socks
    end

    getter peer : String
    getter kind : Kind = Kind::Local
    getter port : Int32
    getter to : Int32?

    def initialize(@peer, @port, @kind = Kind::Local, @to = nil)
    end

    def after_initialize
      raise Error.new("config: forward to invalid peer name #{peer.inspect}") unless Valid.name?(peer)
      {port, to}.each do |value|
        raise Error.new("config: forward with invalid port #{value}") if value && !Valid.port?(value)
      end
      raise Error.new("config: socks forward to #{peer} takes no 'to' port") if kind.socks? && to
    end

    def destination : Int32
      to || port
    end

    # Returns the ssh option that sets this forward up.
    def ssh_args : Array(String)
      case kind
      in .local?  then ["-L", "127.0.0.1:#{port}:localhost:#{destination}"]
      in .remote? then ["-R", "127.0.0.1:#{port}:localhost:#{destination}"]
      in .socks?  then ["-D", "127.0.0.1:#{port}"]
      end
    end

    def to_s(io : IO) : Nil
      case kind
      in .local?  then io << "local :" << port << " -> " << peer << ':' << destination
      in .remote? then io << "remote " << peer << ':' << port << " -> :" << destination
      in .socks?  then io << "socks :" << port << " via " << peer
      end
    end
  end
end
