module SSHBridge
  # :nodoc:
  #
  # Command-line front end. Every subcommand is one `Command` entry; adding a
  # command means adding one entry and its handler.
  module CLI
    extend self

    struct Command
      getter name : String
      getter usage : String
      getter summary : String
      getter min : Int32
      getter max : Int32?
      getter? hidden : Bool

      def initialize(@name, @usage, @summary, @min, @max, @hidden = false, &@action : Array(String) ->)
      end

      def call(args : Array(String)) : Nil
        @action.call(args)
      end

      def accepts?(count : Int32) : Bool
        max = @max
        count >= @min && (max.nil? || count <= max)
      end
    end

    COMMANDS = [
      Command.new("enable", "[--linger]", "Install and start the service, sshd and firewall rules", 0, 1) { |args| CLI.enable(args) },
      Command.new("disable", "", "Stop and remove the service, close discovery/pairing ports", 0, 0) { Service.disable(Config.load) },
      Command.new("restart", "", "Restart the service (after config changes)", 0, 0) { Service.restart },
      Command.new("update", "", "Pull, rebuild and install the newest sshbridge, then restart it", 0, 0) { Update.run },
      Command.new("daemon", "", "Run the daemon in the foreground (the service does this)", 0, 0) { CLI.daemon },
      Command.new("status", "", "Show the daemon, discovered peers and connection health", 0, 0) { CLI.status },
      Command.new("peers", "", "List paired peers", 0, 0) { CLI.peers },
      Command.new("pair", "[PEER|IP]", "Wait for a pairing request, or pair with PEER", 0, 1) { |args| CLI.pair(args.first?) },
      Command.new("unpair", "PEER", "Forget PEER and revoke its access", 1, 1) { |args| CLI.unpair(args.first) },
      Command.new("connect", "PEER", "Open an interactive shell on PEER", 1, 1) { |args| CLI.connect(args.first) },
      Command.new("run", "PEER [--] CMD...", "Run CMD on PEER and exit with its status", 2, nil) { |args| CLI.run_remote(args.first, args[1..]) },
      Command.new("send", "PEER PATH... [--to DIR]", "Copy local PATHs to DIR on PEER (default: inbox)", 2, nil) { |args| CLI.send(args) },
      Command.new("get", "PEER PATH... [--to DIR]", "Copy PATHs from PEER to local DIR (default: inbox)", 2, nil) { |args| CLI.get(args) },
      Command.new("version", "", "Print the version", 0, 0) { puts VERSION },
      Command.new("help", "", "Show this help", 0, 0) { puts CLI.help },
      Command.new("relay", "", "Apply a relayed clipboard or notification event from stdin", 0, 0, hidden: true) { CLI.relay },
    ]

    RSYNC = %w(--archive --partial --mkpath --human-readable --info=progress2)

    def run(argv : Array(String)) : Nil
      name = argv.first? || "help"
      name = "help" if name.in?("-h", "--help")
      name = "version" if name == "--version"
      command = COMMANDS.find(&.name.==(name))
      abort_usage("unknown command '#{name}'") unless command
      args = argv[1..]
      abort_usage("usage: sshbridge #{command.name} #{command.usage}".rstrip) unless command.accepts?(args.size)
      command.call(args)
    rescue ex : Error | IO::Error | Socket::Error | File::Error
      STDERR.puts "sshbridge: #{ex.message}"
      exit 1
    end

    def help : String
      commands = COMMANDS.reject(&.hidden?)
      width = commands.max_of { |command| "#{command.name} #{command.usage}".size }
      String.build do |io|
        io << "sshbridge " << VERSION << " - LAN SSH bridge on top of OpenSSH\n\nUsage:\n"
        commands.each do |command|
          io << "  sshbridge " << "#{command.name} #{command.usage}".ljust(width) << "  " << command.summary << '\n'
        end
      end
    end

    def daemon : Nil
      Daemon.new.run
    end

    def status : Nil
      status = Control.status
      now = Time.utc
      puts "#{status.name}  sshbridge #{status.version}  up #{Format.duration(now - status.started_at)}  service #{Service.enabled? ? "enabled" : "not enabled"}  sshd #{status.sshd}"
      return puts "no peers discovered or paired" if status.peers.empty?
      puts
      rows = status.peers.map do |peer|
        [
          peer.name,
          peer.paired ? "yes" : "no",
          peer.address || "-",
          peer.online ? "online" : "offline (#{Format.ago(peer.last_seen, now)})",
          link(peer, now),
          peer.latency_ms.try { |ms| "#{ms.round(1)}ms" } || "-",
        ]
      end
      print Format.table(%w(PEER PAIRED ADDRESS LAN LINK LATENCY), rows)
      forwards = status.peers.flat_map(&.forwards)
      unless forwards.empty?
        puts
        forwards.each { |forward| puts "forward #{forward}" }
      end
      status.peers.each do |peer|
        next if peer.state == "connected"
        peer.error.try { |error| puts "#{peer.name}: #{error}" }
      end
    end

    # Hands an event a peer's daemon sent over ssh to the local daemon.
    def relay : Nil
      message = STDIN.gets_to_end
      begin
        RelayMessage.from_json(message)
      rescue ex : JSON::Error
        raise Error.new("relay: invalid event (#{ex.message})")
      end
      Control.request("relay", message: message)
    end

    def peers : Nil
      peers = PeerStore.load.values
      return puts "no paired peers" if peers.empty?
      rows = peers.map do |peer|
        [peer.name, "#{peer.user}@#{peer.address}:#{peer.port}", peer.tailnet || "-", peer.paired_at.to_local.to_s("%Y-%m-%d %H:%M")]
      end
      print Format.table(%w(PEER LOGIN TAILNET PAIRED), rows)
    end

    def enable(args : Array(String)) : Nil
      linger = args.first? == "--linger"
      abort_usage("usage: sshbridge enable [--linger]") if args.size > 0 && !linger
      Service.enable(Config.load, linger)
    end

    def pair(target : String?) : Nil
      Control.status # pairing needs the daemon for peer lookup and reload
      config = Config.load
      pairing = Pairing.new(config) { |name, code| confirm(name, code) }
      peer = if target
               pairing.initiate(resolve(target))
             else
               puts "Waiting #{Pairing::TIMEOUT.total_seconds.to_i}s for a pairing request on port #{config.pair_port}/tcp."
               puts "On the other machine run: sshbridge pair #{config.name}"
               pairing.accept
             end
      puts "Paired with #{peer.name} (#{peer.user}@#{peer.address}). Try: ssh #{peer.name}"
      reload
    end

    def unpair(name : String) : Nil
      peer = Registry.remove(name)
      puts "Unpaired #{peer.name}; its key is revoked here. Run 'sshbridge unpair #{Config.load.name}' on #{peer.name} too."
      reload
    end

    def connect(name : String) : NoReturn
      PeerStore.load.fetch(name)
      Process.exec("ssh", SSH.args("--", name))
    end

    def run_remote(name : String, command : Array(String)) : NoReturn
      command = command[1..] if command.first? == "--"
      raise Error.new("usage: sshbridge run PEER [--] CMD...") if command.empty?
      PeerStore.load.fetch(name)
      tty = STDIN.tty? && STDOUT.tty? ? "-t" : "-T"
      Process.exec("ssh", SSH.args(tty, "--", name).concat(command))
    end

    def send(args : Array(String)) : NoReturn
      name, paths, to = transfer_args(args)
      PeerStore.load.fetch(name)
      paths.each { |path| raise Error.new("#{path}: no such file or directory") unless File.exists?(path) }
      rsync(paths, "#{name}:#{to || Config.load.inbox}/")
    end

    def get(args : Array(String)) : NoReturn
      name, paths, to = transfer_args(args)
      PeerStore.load.fetch(name)
      destination = to || (Path.home / Config.load.inbox).to_s
      rsync(paths.map { |path| "#{name}:#{path}" }, "#{destination}/")
    end

    # Splits "PEER PATH... [--to DIR]".
    private def transfer_args(args : Array(String)) : {String, Array(String), String?}
      args = args.dup
      to = nil
      if index = args.index("--to")
        to = args[index + 1]? || raise Error.new("--to needs a directory")
        args.delete_at(index, 2)
      end
      name = args.shift
      raise Error.new("no paths given") if args.empty?
      {name, args, to}
    end

    private def rsync(sources : Array(String), destination : String) : NoReturn
      Process.exec("rsync", RSYNC + ["-e", SSH.rsh, "--"] + sources + [destination])
    rescue ex : File::NotFoundError
      raise Error.new("rsync not found: install it on both machines")
    end

    private def link(peer : PeerStatus, now : Time) : String
      return "-" unless state = peer.state
      since = peer.since
      since ? "#{state} #{Format.duration(now - since)}" : state
    end

    private def resolve(target : String) : String
      return target if Valid.address?(target)
      raise Error.new("'#{target}' is neither a peer name nor an IP address") unless Valid.name?(target)
      peer = Control.status.peers.find { |candidate| candidate.name == target && candidate.online }
      peer.try(&.address) || raise Error.new("'#{target}' is not reachable right now; pass its LAN or Tailscale IP instead")
    end

    private def confirm(name : String, code : String) : Bool
      puts "\nPairing with #{name}. Code: #{code}"
      print "Does #{name} show the same code? [y/N] "
      STDOUT.flush
      STDIN.gets.try(&.strip.downcase).in?("y", "yes")
    end

    private def reload : Nil
      Control.request("reload")
    rescue Error
      puts "Daemon not running; start it: sshbridge enable"
    end

    private def abort_usage(message : String) : NoReturn
      STDERR.puts "sshbridge: #{message}"
      STDERR.puts
      STDERR.puts help
      exit 2
    end
  end
end
