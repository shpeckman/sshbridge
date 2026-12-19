require "random/secure"

module SSHBridge
  # Ties discovery, the per-peer links and the control socket together.
  private class Daemon
    private record Sighting, address : String, at : Time, version : String?

    # How long the event stream waits for the input worker's status.
    INPUT_TIMEOUT = 2.seconds

    @seen = {} of String => Sighting
    @links = {} of String => Link
    @started_at = Time.utc
    @input : Input::Supervisor? = nil

    def initialize
      @config = Config.load
      @store = PeerStore.load
      @relay = Relay.new(@config.name, @config.clipboard, @config.notifications) { |message, data| broadcast(message, data) }
      @queue = JobQueue.new(@config.max_jobs, ->connected?(String), ->on_lan_link?(String)) { |job| ended(job) }
      @shares = Shares.new(@config.name, ->connected?(String)) { |summary, body| @relay.notify(summary, body) }
    end

    def run : Nil
      ::Log.setup(:info, ::Log::IOBackend.new(STDERR))
      Dir.mkdir_p(Paths.runtime_dir, 0o700)
      server = Control::Server.new(Paths.control_socket, events) { |command, request| handle(command, request) }
      beacon = Beacon.new(Random::Secure.hex(8), @config.name, Paths.username, @config.ssh_port, VERSION)
      discovery = Discovery.new(@config, beacon) { |seen, address| sighted(seen, address) }
      reroute
      Registry.reauthorize(@store.values)
      SSH.write_config(@store.values)
      sync_links
      discovery.start
      @relay.start
      @queue.start
      @shares.start
      spawn watch_routes
      spawn watch_releases
      start_input
      {Signal::TERM, Signal::INT}.each(&.trap { shutdown(server, discovery) })
      Log.info { "#{@config.name}: up, #{@store.peers.size} paired peer(s)" }
      server.run
    end

    # What `sshbridge events` reports; a new topic is one entry here.
    private def events : Events
      Events.new({
        "peers"  => -> { peers.select(&.paired).map { |peer| PeerEvent.new(peer) }.to_json },
        "jobs"   => -> { @queue.recent(Events::RECENT).map { |job| JobEvent.new(job) }.to_json },
        "shares" => -> { @shares.list.to_json },
        "input"  => -> { @input.try(&.request("status", timeout: INPUT_TIMEOUT)) || "null" },
      })
    end

    private def handle(command : String, request : JSON::Any) : String
      case command
      when "status" then status.to_json
      when "reload" then reload
      when "relay"  then relayed(request["message"].as_s)
      when "submit"
        job, queued = submit(Job.from_json(request["job"].as_s))
        {job: job, queued: queued}.to_json
      when "jobs"         then @queue.list.to_json
      when "job"          then job(request["id"].as_i).to_json
      when "cancel"       then @queue.cancel(request["id"].as_i).to_json
      when "input_status" then input.request("status")
      when "input_switch" then input.request("switch", request["target"]?.try(&.as_s?))
      when "share_list"   then @shares.list.to_json
      when "share_sync"   then @shares.sync(request["name"].as_s, request["peer"]?.try(&.as_s?)).to_json
      when "share_run"    then @shares.requested(request["name"].as_s, request["peer"].as_s).to_json
      when "share_offer"
        @shares.offered(request["name"].as_s, request["peer"].as_s)
        {ok: true}.to_json
      else raise Error.new("unknown command '#{command}'")
      end
    end

    # Starts sharing input, in a process of its own, when the config has an
    # `input:` section; config changes to it apply on restart.
    private def start_input : Nil
      return unless @config.input
      input = Input::Supervisor.new { |message| @relay.notify("sshbridge input", message) }
      input.start
      @input = input
    end

    private def input : Input::Supervisor
      @input || raise Error.new("input sharing is off; add 'input: {}' to #{Paths.config_file} and run: sshbridge restart")
    end

    private def reload : String
      @config = Config.load
      @store = PeerStore.load
      @queue.max_per_peer = @config.max_jobs
      reroute
      SSH.write_config(@store.values)
      sync_links
      @shares.reload
      {ok: true}.to_json
    end

    # Queues a copy of *request* so clients cannot set its state or history;
    # returns the active job doing the same work instead when there is one.
    private def submit(request : Job) : {Job, Bool}
      raise Error.new("'#{request.peer}' is not paired") unless @store[request.peer]?
      @queue.submit(request.fresh)
    end

    private def job(id : Int32) : Job
      @queue.list.find(&.id.==(id)) || raise Error.new("no job #{id}")
    end

    private def connected?(name : String) : Bool
      @links[name]?.try(&.state.connected?) || false
    end

    # Whether *name*'s link is up and runs over the LAN.
    private def on_lan_link?(name : String) : Bool
      connected?(name) && !@store[name]?.try(&.via_tailnet?)
    end

    private def ended(job : Job) : Nil
      Log.info { "job #{job.id} #{job.state.to_s.downcase}: #{job.label}" }
      title = job.state.done? ? "Done" : "Failed"
      @relay.notify("#{title}: #{job.label}", job.detail)
    end

    private def relayed(json : String) : String
      @relay.apply(RelayMessage.from_json(json))
      {ok: true}.to_json
    end

    # Sends *message* and its *data* to every peer with a connected link, over its master.
    private def broadcast(message : RelayMessage, data : Bytes?) : Nil
      @links.each_value do |link|
        next unless link.state.connected?
        name = link.name
        spawn do
          failure = message.deliver(name, data)
          Log.warn { "relay to #{name} failed: #{failure}" } if failure
        end
      end
    end

    private def sighted(beacon : Beacon, address : String) : Nil
      previous = @seen[beacon.name]?
      @seen[beacon.name] = Sighting.new(address, Time.utc, beacon.version)
      return unless peer = @store[beacon.name]?

      changed = reroute
      if peer.address != address
        Log.info { "#{peer.name}: address #{peer.address} -> #{address}" }
        peer.address = address
        @store.save
        Registry.reauthorize([peer])
        changed << peer unless changed.includes?(peer)
      end
      if changed.empty?
        @links[peer.name]?.try &.wake if previous.nil? || !online?(previous)
      else
        apply_routes(changed)
      end
    end

    # Records the newest release once a day for `sshbridge context`; with
    # `auto_update` also installs it once no job is active.
    private def watch_releases : Nil
      loop do
        Update.record_latest
        auto_update if @config.auto_update
        sleep 1.day
      end
    end

    private def auto_update : Nil
      latest = Update.available || return
      while @queue.list.any?(&.state.active?)
        sleep 10.minutes
      end
      Log.info { "auto_update: installing sshbridge #{latest}" }
      Update.unattended.try { |failure| Log.warn { "auto_update failed: #{failure}" } }
    end

    # Sends peers that left the LAN over the tailnet and back again.
    private def watch_routes : Nil
      loop do
        sleep @config.announce_interval.seconds
        changed = reroute
        apply_routes(changed) unless changed.empty?
      end
    end

    # Updates each peer's route; returns the peers whose route changed.
    private def reroute : Array(Peer)
      @store.values.select do |peer|
        tailnet = !on_lan?(peer.name) && !peer.tailnet.nil?
        next false if peer.via_tailnet? == tailnet
        peer.via_tailnet = tailnet
        Log.info { "#{peer.name}: via #{tailnet ? "tailnet" : "LAN"} (#{peer.host})" }
        true
      end
    end

    private def apply_routes(peers : Array(Peer)) : Nil
      SSH.write_config(@store.values)
      peers.each do |peer|
        @links[peer.name]?.try &.wake
        SSH.close_bulk(peer.name)
      end
    end

    private def on_lan?(name : String) : Bool
      @seen[name]?.try { |sighting| online?(sighting) } || false
    end

    private def sync_links : Nil
      (@links.keys - @store.peers.keys).each do |name|
        @links.delete(name).try &.stop
        SSH.close_bulk(name)
      end
      @store.peers.each_key do |name|
        @links[name] = Link.new(name, @config.forwards(name)).tap(&.start) unless @links.has_key?(name)
      end
    end

    private def online?(sighting : Sighting) : Bool
      Time.utc - sighting.at <= @config.online_window
    end

    private def status : Status
      Status.new(@config.name, VERSION, @started_at, Service.sshd_state, peers, @queue.list.select(&.state.active?))
    end

    private def peers : Array(PeerStatus)
      names = (@store.peers.keys | @seen.keys).sort
      names.map do |name|
        peer, seen, link = @store[name]?, @seen[name]?, @links[name]?
        PeerStatus.new(
          name: name,
          paired: !peer.nil?,
          address: peer.try(&.host) || seen.try(&.address),
          last_seen: seen.try(&.at),
          online: on_lan?(name) || link.try(&.state.connected?) || false,
          state: link.try(&.state.to_s.downcase),
          since: link.try(&.since),
          latency_ms: link.try(&.latency).try(&.total_milliseconds),
          error: link.try(&.error),
          forwards: link.try(&.forwards.map(&.to_s)) || [] of String,
          route: route(name, peer, link),
          version: seen.try(&.version),
        )
      end
    end

    # "lan" or "tailnet" for a peer reachable now, nil otherwise.
    private def route(name : String, peer : Peer?, link : Link?) : String?
      if link.try(&.state.connected?)
        peer.try(&.via_tailnet?) ? "tailnet" : "lan"
      elsif on_lan?(name)
        "lan"
      end
    end

    private def shutdown(server : Control::Server, discovery : Discovery) : NoReturn
      Log.info { "#{@config.name}: shutting down" }
      @queue.shutdown
      @input.try(&.stop)
      @links.each_value(&.stop)
      discovery.close
      server.close
      exit 0
    end
  end
end
