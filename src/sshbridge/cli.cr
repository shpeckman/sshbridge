module SSHBridge
  # :nodoc:
  #
  # Command-line front end. Every subcommand is one `Command` entry; adding a
  # command means adding one entry and its handler.
  module CLI
    extend self

    TO    = Flag.new('t', "to", "DIR", "Destination directory (default: the inbox)", Arg::LocalPath)
    ALL   = Flag.new('a', "all", nil, "Include files that .gitignore excludes")
    WAIT  = Flag.new('w', "wait", nil, "Follow the job until it ends")
    FORCE = Flag.new('f', "force", nil, "Proceed even while jobs are active")
    JSON_ = Flag.new(nil, "json", nil, "Print machine-readable JSON")

    COMMANDS = [
      Command.new("enable", "[-l] [-i]", "Install and start the service, sshd and firewall rules",
        flags: [Flag.new('l', "linger", nil, "Keep the service running while logged out"),
                Flag.new('i', "input", nil, "Also set up input device access, to receive shared input (implied by an input: section)")],
        examples: ["sshbridge enable", "sshbridge enable --linger", "sshbridge enable --input"]) { |inv| Service.enable(Config.load, inv.flag?("linger"), inv.flag?("input")) },
      Command.new("disable", "", "Stop and remove the service, close discovery/pairing ports") { Service.disable(Config.load) },
      Command.new("restart", "[-f]", "Check the config, restart the service and wait until the daemon is up",
        flags: [FORCE]) { |inv| CLI.restart(inv.flag?("force")) },
      Command.new("update", "[-f]", "Pull, rebuild and install the newest sshbridge, then restart it",
        flags: [FORCE]) { |inv| CLI.update(inv.flag?("force")) },
      Command.new("status", "[-p] [--json]", "Show the daemon, peers, their route and connection health",
        flags: [Flag.new('p', "paired", nil, "List paired peers with their login and pairing date"), JSON_],
        examples: ["sshbridge status", "sshbridge status --paired", "sshbridge status --json | jq '.peers[].route'"]) { |inv| CLI.status(inv.flag?("paired"), inv.flag?("json")) },
      Command.new("peers", "[--json]", "List paired peers (same as: status --paired)",
        flags: [JSON_], hidden: true) { |inv| CLI.status(true, inv.flag?("json")) },
      Command.new("pair", "[PEER|IP]", "Wait for a pairing request, or pair with PEER", 0, 1,
        args: [Arg::Target], examples: ["sshbridge pair            # on one machine", "sshbridge pair mainframe  # on the other"]) { |inv| CLI.pair(inv.args.first?) },
      Command.new("unpair", "PEER", "Forget PEER and revoke its access", 1, 1, args: [Arg::Peer]) { |inv| CLI.unpair(inv.args.first) },
      Command.new("connect", "PEER", "Open an interactive shell on PEER (also: sshbridge PEER)", 1, 1,
        args: [Arg::Peer]) { |inv| CLI.connect(inv.args.first) },
      Command.new("login", "[-l] PEER", "Log your user into PEER's desktop past its login screen (needs sudo there)", 1, 1,
        flags: [Flag.new('l', "lock", nil, "Lock the screen once the session is up")], args: [Arg::Peer],
        examples: ["sshbridge login mainframe", "sshbridge login --lock mainframe"]) { |inv| CLI.login(inv.args.first, inv.flag?("lock")) },
      Command.new("reboot", "[-n] PEER", "Reboot PEER (needs sudo there) and wait until it is back", 1, 1,
        flags: [Flag.new('n', "no-wait", nil, "Return once the reboot has started")], args: [Arg::Peer],
        examples: ["sshbridge reboot mainframe && sshbridge login mainframe"]) { |inv| CLI.reboot(inv.args.first, !inv.flag?("no-wait")) },
      Command.new("run", "[-d] PEER CMD...", "Run CMD on PEER; flags after CMD belong to CMD", 2, nil,
        flags: [Flag.new('d', "detach", nil, "Run as a background job (see: sshbridge jobs)")], args: [Arg::Peer, Arg::Text], passthrough: 1,
        examples: ["sshbridge run mainframe df -h", "sshbridge run mainframe -d make -j8"]) { |inv| CLI.run_remote(inv.args.first, inv.args[1..], inv.flag?("detach")) },
      Command.new("dock", "[open|run|read|interrupt|close] PEER [DIR | [-T SECONDS] CMD...]", "Drive a shell on PEER in a kitty window docked below this one (default: open, in DIR)", 1, nil,
        flags: [Flag.new('T', "timeout", "SECONDS", "How long run waits for CMD (default: 60)")], args: [Arg::Choice, Arg::Peer, Arg::Text],
        choices: DOCK_ACTIONS, passthrough: 2,
        examples: ["sshbridge dock mainframe", "sshbridge dock mainframe ~/src/app", "sshbridge dock run mainframe make -j8", "sshbridge dock read mainframe", "sshbridge dock close mainframe"]) { |inv| CLI.dock(inv.args, inv.value("timeout")) },
      Command.new("cp", "[-a] [-w] SOURCE... DEST", "Copy between here and a peer, scp style; PEER:PATH marks the remote side", 2, nil,
        flags: [ALL, WAIT], args: [Arg::Location],
        examples: ["sshbridge cp report.pdf mainframe:     # to the peer's inbox", "sshbridge cp mainframe:logs/ .", "sshbridge cp -w a.iso b.iso mainframe:/srv/iso/"]) { |inv| CLI.copy(inv.args, inv.flag?("wait"), inv.flag?("all")) },
      Command.new("send", "PEER PATH... [-t DIR] [-a] [-w]", "Queue a copy of local PATHs to DIR on PEER (default: inbox)", 2, nil,
        flags: [Flag.new('t', "to", "DIR", "Destination directory on PEER (default: the inbox)", Arg::RemotePath), ALL, WAIT], args: [Arg::Peer, Arg::LocalPath],
        examples: ["sshbridge send mainframe photos/ -t Pictures", "sshbridge send -w mainframe big.iso"]) { |inv| CLI.send(inv.args.first, inv.args[1..], inv.value("to"), inv.flag?("wait"), inv.flag?("all")) },
      Command.new("get", "PEER PATH... [-t DIR] [-a] [-w]", "Queue a copy of PATHs from PEER to local DIR (default: inbox)", 2, nil,
        flags: [TO, ALL, WAIT], args: [Arg::Peer, Arg::RemotePath],
        examples: ["sshbridge get mainframe notes.txt", "sshbridge get mainframe logs/ -t /tmp -w"]) { |inv| CLI.get(inv.args.first, inv.args[1..], inv.value("to"), inv.flag?("wait"), inv.flag?("all")) },
      Command.new("jobs", "[--json]", "List running, queued and recent jobs", flags: [JSON_]) { |inv| CLI.jobs(inv.flag?("json")) },
      Command.new("watch", "[ID]", "Follow a job until it ends (default: the newest active job)", 0, 1,
        args: [Arg::Job]) { |inv| CLI.watch(inv.args.first?) },
      Command.new("cancel", "[ID]", "Stop a queued or running job (default: the newest active job)", 0, 1,
        args: [Arg::Job]) { |inv| CLI.cancel(inv.args.first?) },
      Command.new("logs", "[-f] [-n N]", "Show the service log",
        flags: [Flag.new('f', "follow", nil, "Keep printing new lines"), Flag.new('n', "lines", "N", "Number of lines (default: 50)")]) { |inv| CLI.logs(inv.value("lines"), inv.flag?("follow")) },
      Command.new("doctor", "", "Check sshd, firewall, keys, ssh config, service, Tailscale and every peer") { exit(Doctor.run(Format.color?) ? 0 : 1) },
      Command.new("config", "[show|check|edit|path]", "Show, validate or edit config.yml (default: show)", 0, 1,
        args: [Arg::Choice], choices: %w(show check edit path),
        examples: ["sshbridge config edit", "sshbridge config check && sshbridge restart"]) { |inv| CLI.config(inv.args.first? || "show") },
      Command.new("completion", "SHELL", "Print the shell completion script", 1, 1,
        args: [Arg::Choice], choices: %w(bash zsh fish),
        examples: ["echo 'source <(sshbridge completion bash)' >> ~/.bashrc", "echo 'source <(sshbridge completion zsh)' >> ~/.zshrc", "sshbridge completion fish > ~/.config/fish/completions/sshbridge.fish"]) { |inv| puts Completion.script(inv.args.first) },
      Command.new("daemon", "", "Run the daemon in the foreground (the service does this)") { Daemon.new.run },
      Command.new("version", "", "Print the version") { puts VERSION },
      Command.new("help", "[COMMAND]", "Show help for all commands or one", 0, 1,
        args: [Arg::Subcommand]) { |inv| puts CLI.help(inv.args.first?) },
      Command.new("clipboard", "push|pull PEER", "Copy the files on the clipboard to PEER's clipboard (push) or PEER's to this one (pull)", 2, 2,
        args: [Arg::Choice, Arg::Peer], choices: %w(push pull),
        examples: ["sshbridge clipboard push mainframe", "sshbridge clipboard pull mainframe"]) { |inv| CLI.clipboard(inv.args[0], inv.args[1]) },
      Command.new("input", "[status|switch] [--json] [PEER|local]", "Show where keyboard and pointer input goes, or send it to the next machine, PEER or back here (default: status)", 0, 2,
        flags: [JSON_], args: [Arg::Choice, Arg::Peer], choices: %w(status switch),
        examples: ["sshbridge input", "sshbridge input switch mainframe", "sshbridge input switch local"]) { |inv| CLI.input(inv.args.first? || "status", inv.args[1]?, inv.flag?("json")) },
      Command.new("relay", "", "Apply a relayed clipboard or notification event from stdin", hidden: true) { CLI.relay },
      Command.new("context", "", "Print the paired peers as context for a coding agent's session", hidden: true) { CLI.context },
      Command.new("input-sink", "", "Replay input a peer sends over ssh through local virtual devices", hidden: true) { Input::Sink.run },
      Command.new("__wallet", "KEYFILE", "Open KWallet with a PAM key (run by login on the peer)", 1, 1, hidden: true) { |inv| Machine.open_wallet(inv.args.first) },
      Command.new("__complete", "LINE", "Print completions for a command line", 1, 1, passthrough: 0, hidden: true) { |inv| puts Completion.candidates(inv.args.first).join('\n') },
    ]

    DOCK_ACTIONS = %w(open run read interrupt close)
    DOCK_TIMEOUT = 60

    WATCH_EVERY   = 1.second
    DEFAULT_LINES = 50

    def run(argv : Array(String)) : Nil
      name = argv.first? || "help"
      name = "help" if name.in?("-h", "--help")
      name = "version" if name == "--version"
      command = find(name)
      if command.nil?
        connect(name) if argv.size == 1 && Valid.name?(name) && PeerStore.load[name]?
        raise UsageError.new("unknown command '#{name}'.#{Format.suggest(name, visible.map(&.name) + PeerStore.load.peers.keys)}")
      end
      if invocation = command.parse(argv[1..])
        command.call(invocation)
      else
        puts command.help
      end
    rescue ex : UsageError
      STDERR.puts "sshbridge: #{ex.message}"
      if command = ex.command.try { |name| find(name) }
        STDERR.puts "Usage: sshbridge #{command.name} #{command.usage}".rstrip
        STDERR.puts "See: sshbridge help #{command.name}"
      else
        STDERR.puts "See: sshbridge help"
      end
      exit 2
    rescue ex : Error | IO::Error | Socket::Error | File::Error
      STDERR.puts "sshbridge: #{ex.message}"
      exit 1
    end

    def find(name : String) : Command?
      COMMANDS.find(&.name.==(name))
    end

    def visible : Array(Command)
      COMMANDS.reject(&.hidden?)
    end

    def help(name : String? = nil) : String
      if name
        command = find(name) || raise UsageError.new("unknown command '#{name}'.#{Format.suggest(name, visible.map(&.name))}", "help")
        return command.help
      end
      width = visible.max_of(&.name.size)
      String.build do |io|
        io << "sshbridge " << VERSION << " - LAN SSH bridge on top of OpenSSH\n\n"
        io << "Usage: sshbridge COMMAND [ARGS]\n       sshbridge PEER          (shell on a paired peer)\n\nCommands:\n"
        visible.each { |command| io << "  " << command.name.ljust(width) << "  " << command.summary << '\n' }
        io << "\nRun 'sshbridge help COMMAND' or 'sshbridge COMMAND --help' for options and examples.\n"
      end
    end

    def clipboard(action : String, peer : String) : Nil
      case action
      when "push" then puts Clipboard.push(peer)
      when "pull" then puts Clipboard.pull(peer)
      else
        raise UsageError.new("unknown action '#{action}'.#{Format.suggest(action, find("clipboard").not_nil!.choices)}", "clipboard")
      end
    end

    def input(action : String, target : String?, json : Bool) : Nil
      case action
      when "status"
        raise UsageError.new("unexpected argument '#{target}'", "input") if target
        reply = input_request("input_status")
        return puts reply.to_json if json
        pending = reply["pending"].as_s?
        puts "input:    #{reply["active"].as_s}#{pending ? " (switching to #{pending})" : ""}"
        puts "hotkey:   #{reply["hotkey"].as_s} cycles #{reply["targets"].as_a.join(" → ")}"
        puts "devices:"
        reply["devices"].as_a.each { |device| puts "  #{device["kind"].as_s.ljust(9)} #{device["name"].as_s} (#{device["path"].as_s})" }
        links = reply["links"].as_a
        puts "links:    #{links.empty? ? "none" : links.map { |link| "#{link["peer"].as_s} (#{link["state"].as_s}, pointer scale #{link["scale"]})" }.join(", ")}"
      when "switch"
        reply = target ? input_request("input_switch", target: target) : input_request("input_switch")
        json ? puts(reply.to_json) : puts("input goes to #{reply["active"].as_s}")
      else
        raise UsageError.new("unknown action '#{action}'.#{Format.suggest(action, find("input").not_nil!.choices)}", "input")
      end
    end

    private def input_request(command : String, **fields) : JSON::Any
      reply = JSON.parse(Control.request(command, **fields))
      reply["error"]?.try { |error| raise Error.new("input: #{error.as_s}") }
      reply
    end

    # Hands an event a peer's daemon sent over ssh to the local daemon.
    def relay : Nil
      message = RelayMessage.receive(STDIN)
      begin
        Control.request("relay", message: message.to_json)
      rescue ex
        File.delete?(message.file) unless message.file.empty?
        raise ex
      end
    end

    def status(paired : Bool, json : Bool) : Nil
      return paired_peers(json) if paired
      return puts Control.request("status").strip if json
      status = Control.status
      now = Time.utc
      color = Format.color?
      puts "#{Format.bold(status.name, color)}  sshbridge #{status.version}  up #{Format.duration(now - status.started_at)}"
      puts "sshd #{status.sshd}"
      puts
      if status.peers.empty?
        puts "no peers discovered or paired. Pair one: sshbridge pair"
      else
        rows = status.peers.map do |peer|
          latency = peer.latency_ms.try { |ms| "#{ms.round(1)}ms" } || "-"
          [peer.name, peer.paired ? "yes" : "no", route(peer, now), peer.address || "-", link(peer, now), latency]
        end
        notes = {} of Int32 => String
        status.peers.each_with_index { |peer, index| peer.error.try { |error| notes[index] = error unless peer.state == "connected" } }
        print Format.table(%w(PEER PAIRED ROUTE ADDRESS LINK LATENCY), rows, notes, color)
      end
      forwards = status.peers.flat_map(&.forwards)
      unless forwards.empty?
        puts
        forwards.each { |forward| puts "forward #{forward}" }
      end
      unless status.jobs.empty?
        puts
        print Format.table(%w(JOB STATE TASK PROGRESS), status.jobs.map { |job| [job.id.to_s, job.state.to_s.downcase, job.label, job.detail(now)] }, color: color)
      end
    end

    def restart(force : Bool) : Nil
      ensure_idle(force)
      check_config("not restarting")
      Service.restart
    end

    def update(force : Bool) : Nil
      ensure_idle(force)
      Update.run
    end

    def pair(target : String?) : Nil
      Control.status
      config = Config.load
      pairing = Pairing.new(config) { |name, code| confirm(name, code) }
      peer = if target
               pairing.initiate(resolve(target))
             else
               puts "Waiting #{Pairing::TIMEOUT.total_seconds.to_i}s for a pairing request on port #{config.pair_port}/tcp."
               puts "On the other machine run: sshbridge pair #{config.name}"
               pairing.accept
             end
      puts "Paired with #{peer.name} (#{peer.user}@#{peer.address}). Try: sshbridge #{peer.name}"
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

    def login(name : String, lock : Bool) : NoReturn
      PeerStore.load.fetch(name)
      Machine.login(name, lock)
    end

    def reboot(name : String, wait : Bool) : Nil
      PeerStore.load.fetch(name)
      Machine.reboot(name, wait)
    end

    def run_remote(name : String, command : Array(String), detach : Bool) : Nil
      PeerStore.load.fetch(name)
      return queue(Job.remote(name, command), false) if detach
      tty = STDIN.tty? && STDOUT.tty? ? "-t" : "-T"
      Process.exec("ssh", SSH.args(tty, "--", name, SSH.command(command)))
    end

    def dock(args : Array(String), timeout : String?) : Nil
      action = DOCK_ACTIONS.includes?(args.first) ? args.shift : "open"
      name = args.shift? || raise UsageError.new("missing argument", "dock")
      raise UsageError.new("missing CMD", "dock") if action == "run" && args.empty?
      raise UsageError.new("too many arguments", "dock") if action != "run" && args.size > (action == "open" ? 1 : 0)
      PeerStore.load.fetch(name)
      case action
      when "open"      then puts "dock #{Dock.open(name, args.first?)}: #{name}"
      when "run"       then exit Dock.run(name, args, seconds(timeout))
      when "read"      then print Dock.read(name)
      when "interrupt" then Dock.interrupt(name)
      else                  Dock.close(name)
      end
    end

    # scp-style copy: exactly one side is PEER:PATH.
    def copy(args : Array(String), wait : Bool, all : Bool = false) : Nil
      plan = Copy.parse(args)
      if plan.kind.send?
        send(plan.peer, plan.paths, plan.destination, wait, all)
      else
        get(plan.peer, plan.paths, plan.destination, wait, all)
      end
    end

    def send(name : String, paths : Array(String), to : String?, wait : Bool, all : Bool = false) : Nil
      PeerStore.load.fetch(name)
      paths.each { |path| raise Error.new("#{path}: no such file or directory") unless File.exists?(path) }
      queue(Job.transfer(Job::Kind::Send, name, paths.map { |path| absolute(path) }, SSH.remote_path(to || Config.load.inbox), all), wait)
    end

    def get(name : String, paths : Array(String), to : String?, wait : Bool, all : Bool = false) : Nil
      PeerStore.load.fetch(name)
      destination = to ? absolute(to) : (Path.home / Config.load.inbox).to_s
      queue(Job.transfer(Job::Kind::Get, name, paths.map { |path| SSH.remote_path(path) }, destination, all), wait)
    end

    def jobs(json : Bool) : Nil
      reply = Control.request("jobs")
      return puts reply.strip if json
      jobs = Array(Job).from_json(reply)
      return puts "no jobs" if jobs.empty?
      now = Time.utc
      print Format.table(%w(ID STATE JOB PROGRESS), jobs.map { |job| [job.id.to_s, job.state.to_s.downcase, job.label, job.detail(now)] }, color: Format.color?)
    end

    def watch(id : String?) : NoReturn
      job = id ? fetch_job(job_id(id)) : latest_job(active_only: false)
      puts "job #{job.id}: #{job.label}"
      offset = 0_i64
      loop do
        if job.kind.run?
          offset = tail(Paths.job_log(job.id), offset)
        elsif job.state.active?
          print "\r\e[K#{job.state.to_s.downcase} #{job.detail}"
        end
        break unless job.state.active?
        sleep WATCH_EVERY
        job = fetch_job(job.id)
      end
      tail(Paths.job_log(job.id), offset) if job.kind.run?
      print "\r\e[K" unless job.kind.run?
      puts [job.state.to_s.downcase, job.detail].reject(&.empty?).join("  ")
      exit job.state.done? ? 0 : (job.exit_code.try { |code| code > 0 ? code : nil } || 1)
    end

    def cancel(id : String?) : Nil
      target = id ? job_id(id) : latest_job(active_only: true).id
      job = Job.from_json(Control.request("cancel", id: target))
      puts "cancelled job #{job.id}: #{job.label}"
    end

    def logs(lines : String?, follow : Bool) : NoReturn
      count = lines ? lines.to_i? : DEFAULT_LINES
      raise UsageError.new("'#{lines}' is not a line count", "logs") unless count && count > 0
      Service.logs(count, follow)
    end

    def config(action : String) : Nil
      case action
      when "show"
        puts "# #{Paths.config_file}#{File.exists?(Paths.config_file) ? "" : " (missing; showing defaults)"}"
        puts Config.load.to_yaml.lchop("---\n")
      when "check"
        check_config("invalid")
        puts "#{Paths.config_file}: ok"
      when "path"
        puts Paths.config_file
      when "edit"
        edit_config
      else
        raise UsageError.new("unknown action '#{action}'.#{Format.suggest(action, find("config").not_nil!.choices)}", "config")
      end
    end

    private def edit_config : Nil
      path = Paths.config_file
      Files.write(path, Config.load.to_yaml.lchop("---\n")) unless File.exists?(path)
      editor = ENV["VISUAL"]?.presence || ENV["EDITOR"]?.presence || "vi"
      loop do
        status = Process.run("#{editor} \"$1\"", ["sshbridge-config", path.to_s], shell: true, input: :inherit, output: :inherit, error: :inherit)
        raise Error.new("#{editor} exited with status #{status.exit_code}") unless status.success?
        begin
          Config.load
          break
        rescue ex : Error
          STDERR.puts "sshbridge: #{ex.message}"
          print "Edit again? [Y/n] "
          raise Error.new("#{path} left invalid; the daemon keeps its old settings until fixed") if STDIN.gets.try(&.strip.downcase).in?("n", "no")
        end
      end
      puts "#{path}: ok"
      return unless Service.installed? && Control.ping
      print "Restart the daemon to apply? [Y/n] "
      Service.restart unless STDIN.gets.try(&.strip.downcase).in?("n", "no")
    end

    private def check_config(context : String) : Nil
      Config.load
    rescue ex : Error
      raise Error.new("#{context}: #{ex.message}\nFix it with: sshbridge config edit")
    end

    private def paired_peers(json : Bool) : Nil
      peers = PeerStore.load.values
      return puts peers.to_json if json
      return puts "no paired peers. Pair one: sshbridge pair" if peers.empty?
      now = Time.utc
      live = begin
        Control.status.peers.to_h { |peer| {peer.name, peer} }
      rescue Error
        {} of String => PeerStatus
      end
      rows = peers.map do |peer|
        state = live[peer.name]?
        [peer.name, state ? route(state, now) : "?", "#{peer.user}@#{peer.address}:#{peer.port}", peer.tailnet || "-", peer.paired_at.to_local.to_s("%Y-%m-%d %H:%M")]
      end
      print Format.table(%w(PEER ROUTE LOGIN TAILNET PAIRED), rows, color: Format.color?)
    end

    private def queue(job : Job, wait : Bool) : Nil
      reply = JSON.parse(Control.request("submit", job: job.to_json))
      job = Job.from_json(reply["job"].to_json)
      queued = reply["queued"].as_bool
      return watch(job.id.to_s) if wait
      puts queued ? "job #{job.id} queued: #{job.label}" : "job #{job.id} already #{job.state.to_s.downcase}: #{job.label}"
      puts "follow: sshbridge watch #{job.id}   stop: sshbridge cancel #{job.id}"
    end

    private def latest_job(active_only : Bool) : Job
      jobs = Array(Job).from_json(Control.request("jobs"))
      active = jobs.select(&.state.active?).max_by?(&.id)
      return active if active
      raise Error.new("no active jobs (see: sshbridge jobs)") if active_only
      jobs.max_by?(&.id) || raise Error.new("no jobs yet")
    end

    private def fetch_job(id : Int32) : Job
      Job.from_json(Control.request("job", id: id))
    end

    # Copies new bytes of *path* from *offset* to stdout; returns the new offset.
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
      text.to_i? || raise UsageError.new("'#{text}' is not a job id (see: sshbridge jobs)")
    end

    # Absolute path that keeps a trailing slash (rsync: copy contents).
    private def absolute(path : String) : String
      full = File.expand_path(path)
      path.ends_with?('/') && !full.ends_with?('/') ? "#{full}/" : full
    end

    private def seconds(text : String?) : Time::Span
      return DOCK_TIMEOUT.seconds unless text
      value = text.to_i?
      raise UsageError.new("invalid timeout '#{text}': expected whole seconds above 0", "dock") unless value && value > 0
      value.seconds
    end

    private def ensure_idle(force : Bool) : Nil
      return if force
      active = begin
        Control.status.jobs.count(&.state.active?)
      rescue Error
        0
      end
      raise Error.new("#{active} job(s) still active (see: sshbridge jobs); wait, cancel them or pass --force") if active > 0
    end

    # Prints one line per paired peer for an agent's SessionStart hook, with
    # the peer's sshbridge version when it differs, plus a line when a newer
    # release exists; prints nothing otherwise so the hook adds no noise.
    def context : Nil
      peers = PeerStore.load.values
      unless peers.empty?
        live = begin
          Control.status.peers.to_h { |peer| {peer.name, peer} }
        rescue Error
          {} of String => PeerStatus
        end
        now = Time.utc
        puts "sshbridge peers paired with this machine (use the sshbridge skill to run commands or copy files there):"
        peers.each do |peer|
          state = live[peer.name]?
          line = "- #{peer.name}: #{peer.user}@#{peer.address}, #{state ? route(state, now) : "daemon not running"}"
          version = state.try(&.version)
          line += ", runs sshbridge #{version} (this machine #{VERSION})" if version && version != VERSION
          puts line
        end
      end
      if latest = Update.available
        puts "sshbridge #{VERSION} is installed; #{latest} is available. Tell the user to run: sshbridge update"
      end
    end

    private def route(peer : PeerStatus, now : Time) : String
      peer.route || (peer.online ? "online" : "offline (#{Format.ago(peer.last_seen, now)})")
    end

    private def link(peer : PeerStatus, now : Time) : String
      state = peer.state || return "-"
      since = peer.since
      since ? "#{state} #{Format.duration(now - since)}" : state
    end

    private def resolve(target : String) : String
      return target if Valid.address?(target)
      raise Error.new("'#{target}' is neither a peer name nor an IP address") unless Valid.name?(target)
      peers = Control.status.peers
      peers.find { |peer| peer.name == target && peer.online }.try(&.address) ||
        raise Error.new("'#{target}' is not reachable right now.#{Format.suggest(target, peers.map(&.name))} Pass its LAN or Tailscale IP instead")
    end

    private def confirm(name : String, code : String) : Bool
      color = Format.color?
      bar = "─" * (code.size + 6)
      puts
      puts "Pairing with #{Format.bold(name, color)}. Compare this code with the one #{name} shows:"
      puts "  ┌#{bar}┐"
      puts "  │   #{Format.bold(code, color)}   │"
      puts "  └#{bar}┘"
      print "Same code on #{name}? [y/N] "
      STDIN.gets.try(&.strip.downcase).in?("y", "yes")
    end

    private def reload : Nil
      Control.request("reload")
    rescue Error
      puts "Daemon not running; start it: sshbridge enable"
    end
  end
end
