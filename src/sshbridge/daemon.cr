require "random/secure"

module SSHBridge
  # Ties discovery, the per-peer links and the control socket together.
  private class Daemon
    private record Sighting, address : String, at : Time

    @seen = {} of String => Sighting
    @links = {} of String => Link
    @started_at = Time.utc

    def initialize
      @config = Config.load
      @store = PeerStore.load
    end

    def run : Nil
      ::Log.setup(:info, ::Log::IOBackend.new(STDERR))
      Dir.mkdir_p(Paths.runtime_dir, 0o700)
      server = Control::Server.new(Paths.control_socket) { |command| handle(command) }
      beacon = Beacon.new(Random::Secure.hex(8), @config.name, Paths.username, @config.ssh_port)
      discovery = Discovery.new(@config, beacon) { |seen, address| sighted(seen, address) }
      SSH.write_config(@store.values)
      sync_links
      discovery.start
      {Signal::TERM, Signal::INT}.each(&.trap { shutdown(server, discovery) })
      Log.info { "#{@config.name}: up, #{@store.peers.size} paired peer(s)" }
      server.run
    end

    private def handle(command : String) : String
      case command
      when "status" then status.to_json
      when "reload" then reload
      else               raise Error.new("unknown command '#{command}'")
      end
    end

    private def reload : String
      @store = PeerStore.load
      SSH.write_config(@store.values)
      sync_links
      {ok: true}.to_json
    end

    private def sighted(beacon : Beacon, address : String) : Nil
      previous = @seen[beacon.name]?
      @seen[beacon.name] = Sighting.new(address, Time.utc)
      return unless peer = @store[beacon.name]?

      if peer.address != address
        Log.info { "#{peer.name}: address #{peer.address} -> #{address}" }
        peer.address = address
        @store.save
        SSH.write_config(@store.values)
        @links[peer.name]?.try &.wake
      elsif previous.nil? || !online?(previous)
        @links[peer.name]?.try &.wake
      end
    end

    private def sync_links : Nil
      (@links.keys - @store.peers.keys).each { |name| @links.delete(name).try &.stop }
      @store.peers.each_key do |name|
        @links[name] = Link.new(name).tap(&.start) unless @links.has_key?(name)
      end
    end

    private def online?(sighting : Sighting) : Bool
      Time.utc - sighting.at <= @config.online_window
    end

    private def status : Status
      names = (@store.peers.keys | @seen.keys).sort
      peers = names.map do |name|
        peer, seen, link = @store[name]?, @seen[name]?, @links[name]?
        PeerStatus.new(
          name: name,
          paired: !peer.nil?,
          address: peer.try(&.address) || seen.try(&.address),
          last_seen: seen.try(&.at),
          online: seen ? online?(seen) : false,
          state: link.try(&.state.to_s.downcase),
          since: link.try(&.since),
          latency_ms: link.try(&.latency).try(&.total_milliseconds),
          error: link.try(&.error),
        )
      end
      Status.new(@config.name, VERSION, @started_at, Service.sshd_state, peers)
    end


    private def shutdown(server : Control::Server, discovery : Discovery) : NoReturn
      Log.info { "#{@config.name}: shutting down" }
      @links.each_value(&.stop)
      discovery.close
      server.close
      exit 0
    end
  end
end
