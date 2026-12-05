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
      Command.new("restart", "[--force]", "Restart the service (after config changes)", 0, 1) { |args| CLI.restart(args) },
      Command.new("update", "[--force]", "Pull, rebuild and install the newest sshbridge, then restart it", 0, 1) { |args| CLI.update(args) },
      Command.new("daemon", "", "Run the daemon in the foreground (the service does this)", 0, 0) { CLI.daemon },
      Command.new("status", "", "Show the daemon, discovered peers and connection health", 0, 0) { CLI.status },
      Command.new("peers", "", "List paired peers", 0, 0) { CLI.peers },
      Command.new("pair", "[PEER|IP]", "Wait for a pairing request, or pair with PEER", 0, 1) { |args| CLI.pair(args.first?) },
      Command.new("unpair", "PEER", "Forget PEER and revoke its access", 1, 1) { |args| CLI.unpair(args.first) },
      Command.new("connect", "PEER", "Open an interactive shell on PEER", 1, 1) { |args| CLI.connect(args.first) },
      Command.new("run", "[-d] PEER [--] CMD...", "Run CMD on PEER; -d runs it as a background job", 2, nil) { |args| CLI.run_remote(args) },
      Command.new("send", "PEER PATH... [--to DIR] [--wait]", "Queue a copy of local PATHs to DIR on PEER (default: inbox)", 2, nil) { |args| CLI.send(args) },
      Command.new("get", "PEER PATH... [--to DIR] [--wait]", "Queue a copy of PATHs from PEER to local DIR (default: inbox)", 2, nil) { |args| CLI.get(args) },
      Command.new("jobs", "", "List running, queued and recent jobs", 0, 0) { CLI.jobs },
      Command.new("watch", "ID", "Follow a job's progress or output until it ends", 1, 1) { |args| CLI.watch(args.first) },
      Command.new("cancel", "ID", "Stop a queued or running job", 1, 1) { |args| CLI.cancel(args.first) },
      Command.new("version", "", "Print the version", 0, 0) { puts VERSION },
      Command.new("help", "", "Show this help", 0, 0) { puts CLI.help },
      Command.new("relay", "", "Apply a relayed clipboard or notification event from stdin", 0, 0, hidden: true) { CLI.relay },
    ]

    WATCH_EVERY = 1.second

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
      unless status.jobs.empty?
        puts
        status.jobs.each { |job| puts "job #{job.id}  #{job.label}  #{job.detail(now)}" }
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

    def restart(args : Array(String)) : Nil
      ensure_idle(force?(args, "restart"))
      Service.restart
    end

    def update(args : Array(String)) : Nil
      ensure_idle(force?(args, "update"))
      Update.run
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

    def run_remote(args : Array(String)) : Nil
      args = args.dup
      detach = args.first? == "-d"
      args.shift if detach
      name = args.shift? || raise Error.new("usage: sshbridge run [-d] PEER [--] CMD...")
      args.shift if args.first? == "--"
      raise Error.new("usage: sshbridge run [-d] PEER [--] CMD...") if args.empty?
      PeerStore.load.fetch(name)
      return queue(Job.remote(name, args), false) if detach
      tty = STDIN.tty? && STDOUT.tty? ? "-t" : "-T"
      Process.exec("ssh", SSH.args(tty, "--", name).concat(args))
    end

    def send(args : Array(String)) : Nil
      name, paths, to, wait = transfer_args(args)
      PeerStore.load.fetch(name)
      paths.each { |path| raise Error.new("#{path}: no such file or directory") unless File.exists?(path) }
      queue(Job.transfer(Job::Kind::Send, name, paths.map { |path| absolute(path) }, to || Config.load.inbox), wait)
    end

    def get(args : Array(String)) : Nil
      name, paths, to, wait = transfer_args(args)
      PeerStore.load.fetch(name)
      destination = to ? absolute(to) : (Path.home / Config.load.inbox).to_s
      queue(Job.transfer(Job::Kind::Get, name, paths, destination), wait)
    end

    def jobs : Nil
      jobs = Array(Job).from_json(Control.request("jobs"))
      return puts "no jobs" if jobs.empty?
      now = Time.utc
      rows = jobs.map { |job| [job.id.to_s, job.state.to_s.downcase, job.label, job.detail(now)] }
      print Format.table(%w(ID STATE JOB PROGRESS), rows)
    end

    # Follows a job until it ends and exits with its outcome. Ctrl-C stops
    # following; the job keeps running in the daemon.
    def watch(id : String) : NoReturn
      id = job_id(id)
      job = fetch_job(id)
      puts job.label
      offset = 0_i64
      loop do
        if job.kind.run?
          offset = tail(Paths.job_log(id), offset)
        elsif job.state.active?
          print "\r\e[K#{job.state.to_s.downcase}  #{job.detail}"
          STDOUT.flush
        end
        break unless job.state.active?
        sleep WATCH_EVERY
        job = fetch_job(id)
      end
      tail(Paths.job_log(id), offset) if job.kind.run?
      print "\r\e[K" unless job.kind.run?
      puts [job.state.to_s.downcase, job.detail].reject(&.empty?).join("  ")
      exit job.state.done? ? 0 : (job.exit_code.try { |code| code > 0 ? code : nil } || 1)
    end

    def cancel(id : String) : Nil
      job = Job.from_json(Control.request("cancel", id: job_id(id)))
      puts "cancelled job #{job.id}: #{job.label}"
    end

    # Hands *job* to the daemon, then follows it when *wait* is set.
    private def queue(job : Job, wait : Bool) : Nil
      job = Job.from_json(Control.request("submit", job: job.to_json))
      return watch(job.id.to_s) if wait
      puts "job #{job.id} queued: #{job.label}"
      puts "follow: sshbridge watch #{job.id}"
    end

    private def fetch_job(id : Int32) : Job
      Job.from_json(Control.request("job", id: id))
    end

    # Prints what was appended to *path* since *offset*; returns the new offset.
    private def tail(path : Path, offset : Int64) : Int64
      return offset unless File.exists?(path)
      File.open(path) do |file|
        file.seek(offset)
        IO.copy(file, STDOUT)
        STDOUT.flush
        file.pos.to_i64
      end
    end

    private def job_id(text : String) : Int32
      text.to_i? || raise Error.new("'#{text}' is not a job id")
    end

    # Expands *path* against the current directory, keeping a trailing slash
    # because rsync copies a directory's contents instead of the directory then.
    private def absolute(path : String) : String
      expanded = File.expand_path(path)
      path.ends_with?('/') && !expanded.ends_with?('/') ? "#{expanded}/" : expanded
    end

    private def force?(args : Array(String), command : String) : Bool
      abort_usage("usage: sshbridge #{command} [--force]") unless args.empty? || args == ["--force"]
      !args.empty?
    end

    # Refuses to stop the daemon while it runs jobs, unless *force* is set.
    private def ensure_idle(force : Bool) : Nil
      return if force
      active = begin
        Control.status.jobs.size
      rescue Error
        0
      end
      return if active.zero?
      raise Error.new("#{active} job(s) still active (see: sshbridge jobs); wait, cancel them or pass --force")
    end

    # Splits "PEER PATH... [--to DIR] [--wait]".
    private def transfer_args(args : Array(String)) : {String, Array(String), String?, Bool}
      args = args.dup
      wait = !args.delete("--wait").nil?
      to = nil
      if index = args.index("--to")
        to = args[index + 1]? || raise Error.new("--to needs a directory")
        args.delete_at(index, 2)
      end
      name = args.shift? || raise Error.new("no peer given")
      raise Error.new("no paths given") if args.empty?
      {name, args, to, wait}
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
