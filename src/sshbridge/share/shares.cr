require "json"

module SSHBridge
  # :nodoc:
  #
  # A share's sync state with one peer, as `sshbridge share list --json` prints it.
  struct ShareLinkStatus
    include JSON::Serializable

    getter peer : String
    getter state : String
    getter synced_at : Time?
    getter last : String?
    getter error : String?
    getter conflicts : Array(String)

    def initialize(@peer, @state, @synced_at, @last, @error, @conflicts)
    end
  end

  # :nodoc:
  struct ShareStatus
    include JSON::Serializable

    getter name : String
    getter path : String
    getter? live : Bool
    getter peers : Array(ShareLinkStatus)

    def initialize(@name, @path, @live, @peers)
    end
  end

  # Runs the shares in the daemon: one worker per share and peer, and an
  # inotify watch per live share.
  private class Shares
    # Quiet time after a change before syncing, so bursts sync once.
    SETTLE = 1.second
    # Interval of the catch-up sync of live shares.
    PERIOD = 5.minutes

    # Syncs one share with one peer. The machine whose name sorts first runs
    # the sync; the other asks it to over ssh.
    private class Pair
      getter peer : String
      getter state = "waiting"
      getter synced_at : Time? = nil
      getter last : String? = nil
      getter error : String? = nil
      getter conflicts = [] of String
      property share : Share

      @trigger = Channel(Nil).new(1)
      @mutex = Mutex.new
      @stopped = false
      @online = false
      @offered = false

      def initialize(@share, @peer, @me : String, @connected : String -> Bool, @notify : String, String ->)
      end

      def leader? : Bool
        @me < @peer
      end

      def start : Nil
        spawn run
      end

      def stop : Nil
        @stopped = true
        poke
      end

      # Asks for a live sync soon.
      def poke : Nil
        select
        when @trigger.send(nil)
        else
        end
      end

      # Notes whether the peer's link is up; coming up triggers a sync.
      def online=(online : Bool) : Nil
        poke if online && !@online
        @online = online
      end

      # Syncs now and returns the outcome.
      def sync : ShareSync::Outcome
        @mutex.synchronize do
          @state = "syncing"
          offer unless @offered
          outcome = leader? ? ShareSync.new(@share, @peer, @me).run : ask
          @state = "synced"
          @synced_at = Time.utc
          @last = outcome.to_s
          @error = nil
          unless outcome.conflicts.empty?
            @conflicts = (@conflicts + outcome.conflicts).uniq.last(20)
            @notify.call("Share #{@share.name}: #{outcome.conflicts.size} conflict(s) with #{@peer}", outcome.conflicts.first(5).join("\n"))
          end
          outcome
        rescue ex
          @state = "failed"
          @error = ex.message
          raise ex
        end
      end

      private def run : Nil
        until @stopped
          select
          when @trigger.receive
          when timeout(PERIOD)
          end
          break if @stopped
          next unless @share.live?
          sleep SETTLE
          select
          when @trigger.receive
          else
          end
          next @state = "offline" unless @connected.call(@peer)
          begin
            outcome = sync
            Log.info { "share #{@share.name} with #{@peer}: #{outcome}" } if outcome.pushed + outcome.pulled + outcome.trashed > 0
          rescue ex
            Log.warn { "share #{@share.name} with #{@peer}: #{ex.message}" }
          end
        end
      end

      # Shares the directory with the peer, which takes it into ~/Shared/NAME
      # unless it shares it already; once per daemon run.
      private def offer : Nil
        ShareSync.tool(@peer, "offer", @share.name, @me)
        @offered = true
      end

      # Has the peer's daemon run the sync.
      private def ask : ShareSync::Outcome
        output = IO::Memory.new
        error = IO::Memory.new
        args = SSH.args("-o", "BatchMode=yes", "--", @peer, "sshbridge", "__share", "sync", @share.name, @me)
        status = Process.run("ssh", args, output: output, error: error)
        raise Error.new(error.to_s.lines.last?.try(&.lchop("sshbridge: ")) || "ssh exited #{status.exit_code}") unless status.success?
        ShareSync::Outcome.from_json(output.to_s).mirrored
      end
    end

    @pairs = {} of {String, String} => Pair
    @watches = {} of String => ShareWatch

    def initialize(@me : String, @connected : String -> Bool, &@notify : String, String ->)
      @store = ShareStore.load
    end

    def start : Nil
      apply
      spawn watch_links
    end

    # Rereads the shares after `sshbridge share` changed them.
    def reload : Nil
      @store = ShareStore.load
      apply
    end

    def list : Array(ShareStatus)
      @store.shares.values.sort_by(&.name).map do |share|
        peers = share.peers.map do |peer|
          pair = @pairs[{share.name, peer}]?
          ShareLinkStatus.new(peer, pair.try(&.state) || "waiting", pair.try(&.synced_at), pair.try(&.last), pair.try(&.error), pair.try(&.conflicts) || [] of String)
        end
        ShareStatus.new(share.name, share.path, share.live?, peers)
      end
    end

    # Syncs share *name* with *peer*, or with every peer; returns the outcome per peer.
    def sync(name : String, peer : String?) : Hash(String, String)
      share = peer ? @store.offered(name, peer) : @store.fetch(name)
      (peer ? [peer] : share.peers).each_with_object({} of String => String) do |target, results|
        pair = @pairs[{name, target}]? || raise Error.new("share '#{name}' is not shared with #{target}")
        results[target] = begin
          raise Error.new("#{target} is offline") unless @connected.call(target)
          pair.sync.to_s
        rescue ex
          "failed: #{ex.message}"
        end
      end
    end

    # Runs the sync *peer* asked for and returns the outcome.
    def requested(name : String, peer : String) : ShareSync::Outcome
      @store.offered(name, peer)
      pair = @pairs[{name, peer}]? || raise Error.new("share '#{name}' is not shared with #{peer}")
      pair.sync
    end

    # Picks up share *name*, which *peer* just shared with this machine, and
    # tells the user where it lives.
    def offered(name : String, peer : String) : Nil
      reload
      @store[name]?.try { |share| @notify.call("#{peer} shared '#{name}'", "Synced in #{share.path}") }
    end

    private def apply : Nil
      wanted = @store.shares.values.flat_map { |share| share.peers.map { |peer| { {share.name, peer}, share } } }.to_h
      (@pairs.keys - wanted.keys).each { |key| @pairs.delete(key).try &.stop }
      wanted.each do |key, share|
        if pair = @pairs[key]?
          pair.share = share
        else
          @pairs[key] = Pair.new(share, key[1], @me, @connected, @notify).tap(&.start)
        end
      end
      live = @store.shares.values.select(&.live?).to_h { |share| {share.name, share} }
      (@watches.keys - live.keys).each { |name| @watches.delete(name).try &.stop }
      live.each_value do |share|
        next if @watches.has_key?(share.name)
        name = share.name
        watch = ShareWatch.new(share.root) { changed(name) }
        @watches[name] = watch.tap(&.start)
      rescue ex
        Log.warn { "share #{share.name}: cannot watch #{share.path}: #{ex.message}" }
      end
    end

    private def changed(name : String) : Nil
      @pairs.each { |key, pair| pair.poke if key[0] == name }
    end

    private def watch_links : Nil
      loop do
        @pairs.each_value { |pair| pair.online = @connected.call(pair.peer) }
        sleep 5.seconds
      end
    end
  end
end
