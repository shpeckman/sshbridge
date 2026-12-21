module SSHBridge
  # :nodoc:
  #
  # Command-line front end. Every subcommand is one `Command` entry; adding a
  # command means adding one entry and its handler.
  module CLI
    extend self

    TO       = Flag.new('t', "to", "DIR", "Destination directory (default: inbox)", Arg::LocalPath)
    ALL      = Flag.new('a', "all", nil, "Include .git and files git ignores")
    WAIT     = Flag.new('w', "wait", nil, "Follow the job until it ends (default on a terminal)")
    DETACH   = Flag.new('d', "detach", nil, "Queue the job and return (default without a terminal)")
    FORCE    = Flag.new('f', "force", nil, "Proceed while jobs are active")
    JSON_    = Flag.new(nil, "json", nil, "Print JSON")
    JOB_JSON = Flag.new(nil, "json", nil, "Print the job as JSON (with --wait: when done)")
    DRY_RUN  = Flag.new('n', "dry-run", nil, "List what would be copied or deleted; copy nothing")
    DELETE   = Flag.new(nil, "delete", nil, "Delete files the source lacks (moved to .sshbridge-trash/)")
    # Flags every transfer command takes after its own.
    TRANSFER = [ALL, DELETE, DRY_RUN, DETACH, WAIT, JOB_JSON]

    COMMANDS = [
      Command.new("enable", "[-l] [-i]", "Install service, sshd and firewall rules", group: Group::Setup,
        notes: "Starts the service and enables sshd; root steps ask first.",
        flags: [Flag.new('l', "linger", nil, "Keep the service running while logged out"),
                Flag.new('i', "input", nil, "Allow receiving shared input (implied by input:)")],
        examples: ["sshbridge enable", "sshbridge enable --linger", "sshbridge enable --input"]) { |inv| Service.enable(Config.load, inv.flag?("linger"), inv.flag?("input")) },
      Command.new("disable", "", "Remove service, close firewall ports", group: Group::Setup) { Service.disable(Config.load) },
      Command.new("restart", "[-f]", "Restart the daemon", group: Group::Setup,
        notes: "Checks the config first and waits until the daemon is up.",
        flags: [FORCE]) { |inv| CLI.restart(inv.flag?("force")) },
      Command.new("update", "[-f] [-p]", "Update this machine", group: Group::Setup,
        notes: "Installs the newest GitHub release (sudo) when it is newer and restarts sshbridge on this machine; peers are not touched.\nWith --plugins, also installs or updates the Claude Code plugin and the pi extension here.",
        flags: [FORCE, Flag.new('p', "plugins", nil, "Also update the agent plugins")],
        examples: ["sshbridge update", "sshbridge update -p     # sshbridge and the agent plugins"]) { |inv| CLI.update(inv.flag?("force"), inv.flag?("plugins")) },
      Command.new("doctor", "", "Diagnose setup and peers", group: Group::Setup,
        notes: "Checks sshd, firewall, keys, ssh config, service, Tailscale and every peer.") { exit(Doctor.run(Format.color?) ? 0 : 1) },
      Command.new("logs", "[-f] [-n N]", "Show the daemon log", group: Group::Setup,
        flags: [Flag.new('f', "follow", nil, "Keep printing new lines"), Flag.new('n', "lines", "N", "Number of lines (default: 50)")]) { |inv| CLI.logs(inv.value("lines"), inv.flag?("follow")) },
      Command.new("config", "[show|check|edit|path]", "Show, check or edit config.yml", 0, 1, group: Group::Setup,
        args: [Arg::Choice], default: "show",
        actions: [Action.new("show", "", [Arg::None]), Action.new("check", "", [Arg::None]),
                  Action.new("edit", "", [Arg::None]), Action.new("path", "", [Arg::None])],
        examples: ["sshbridge config edit", "sshbridge config check && sshbridge restart"]) { |inv| CLI.config(inv.args.first? || "show") },
      Command.new("completion", "SHELL", "Print shell completion", 1, 1, group: Group::Setup,
        args: [Arg::Choice], choices: %w(bash zsh fish),
        examples: ["echo 'source <(sshbridge completion bash)' >> ~/.bashrc", "echo 'source <(sshbridge completion zsh)' >> ~/.zshrc", "sshbridge completion fish > ~/.config/fish/completions/sshbridge.fish"]) { |inv| puts Completion.script(inv.args.first) },
      Command.new("help", "[COMMAND]", "Show help", 0, 1, group: Group::Setup,
        args: [Arg::Subcommand]) { |inv| puts CLI.help(inv.args.first?, Format.color?) },
      Command.new("status", "[-p] [--json]", "Show daemon and peer status", group: Group::Peers,
        flags: [Flag.new('p', "paired", nil, "List paired peers"), JSON_],
        examples: ["sshbridge status", "sshbridge status --paired", "sshbridge status --json | jq '.peers[].route'"]) { |inv| CLI.status(inv.flag?("paired"), inv.flag?("json")) },
      Command.new("pair", "[PEER|IP]", "Pair with a machine", 0, 1, group: Group::Peers,
        notes: "Without PEER, waits for a pairing request.",
        args: [Arg::Target], examples: ["sshbridge pair            # on one machine", "sshbridge pair mainframe  # on the other"]) { |inv| CLI.pair(inv.args.first?) },
      Command.new("unpair", "PEER", "Forget a peer", 1, 1, group: Group::Peers, notes: "Also revokes its access here; run it on both machines.", args: [Arg::Peer]) { |inv| CLI.unpair(inv.args.first) },
      Command.new("connect", "[PEER]", "Open a shell on PEER", 1, 1, group: Group::Peers,
        notes: "Starts in this directory's counterpart below the peer's home, when it exists. Also: sshbridge PEER",
        args: [Arg::Peer], peer: true) { |inv| CLI.connect(inv.args.first) },
      Command.new("login", "[-l] PEER", "Log into PEER's desktop", 1, 1, group: Group::Peers,
        notes: "Passes its login screen; needs sudo on PEER.",
        flags: [Flag.new('l', "lock", nil, "Lock the screen afterwards")], args: [Arg::Peer],
        examples: ["sshbridge login mainframe", "sshbridge login --lock mainframe"]) { |inv| CLI.login(inv.args.first, inv.flag?("lock")) },
      Command.new("reboot", "[-n] PEER", "Reboot PEER and wait", 1, 1, group: Group::Peers, notes: "Needs sudo on PEER.",
        flags: [Flag.new('n', "no-wait", nil, "Return once the reboot starts")], args: [Arg::Peer],
        examples: ["sshbridge reboot mainframe && sshbridge login mainframe"]) { |inv| CLI.reboot(inv.args.first, !inv.flag?("no-wait")) },
      Command.new("run", "[-d [--label TEXT] [--json]] [PEER] CMD...", "Run a command on PEER", 2, nil, group: Group::Remote, notes: "Flags after CMD belong to CMD.",
        flags: [Flag.new('d', "detach", nil, "Run as a background job"),
                Flag.new(nil, "label", "TEXT", "Show TEXT for CMD in job lists (with --detach)", Arg::Text),
                Flag.new(nil, "json", nil, "Print the job as JSON (with --detach)")], args: [Arg::Peer, Arg::Text], passthrough: 1, peer: true,
        examples: ["sshbridge run df -h", "sshbridge run mainframe -d make -j8"]) { |inv| CLI.run_remote(inv.args.first, inv.args[1..], inv.flag?("detach"), inv.flag?("json"), inv.value("label")) },
      Command.new("dock", "[ACTION] [PEER] [ARGS...]", "Shell on PEER in a docked kitty window", 1, nil, group: Group::Remote,
        notes: "The window opens below this one; run, read, interrupt and close drive it.",
        flags: [Flag.new('T', "timeout", "SECONDS", "Seconds run waits for CMD (default: 60)")], args: [Arg::Choice], passthrough: 2, default: "open", peer: true,
        actions: [Action.new("open", "[PEER] [DIR]", [Arg::Peer, Arg::Text, Arg::None]),
                  Action.new("run", "[-T SECONDS] [PEER] CMD...", [Arg::Peer, Arg::Text], 2),
                  Action.new("read", "[PEER]", [Arg::Peer, Arg::None]),
                  Action.new("interrupt", "[PEER]", [Arg::Peer, Arg::None]),
                  Action.new("close", "[PEER]", [Arg::Peer, Arg::None])],
        examples: ["sshbridge dock", "sshbridge dock mainframe ~/src/app", "sshbridge dock run make -j8", "sshbridge dock read", "sshbridge dock close"]) { |inv| CLI.dock(inv.args, inv.value("timeout")) },
      Command.new("cp", "[-a] [--delete] [-n] [-d|-w] [--json] SOURCE... DEST", "Copy files, scp style", 2, nil, group: Group::Files,
        notes: "PEER:PATH marks the remote side; PEER: alone is its inbox; :PATH uses the default peer.\nOne SOURCE and a DEST without trailing / that is not a directory: DEST is the copy's name.\nA directory SOURCE ending in / copies its contents; without /, the directory itself.",
        flags: TRANSFER, args: [Arg::Location],
        examples: ["sshbridge cp report.pdf :     # to the peer's inbox", "sshbridge cp mainframe:logs/ .", "sshbridge cp notes.txt :notes-old.txt", "sshbridge cp -d a.iso b.iso :/srv/iso/"]) { |inv| CLI.copy(inv.args, Transfer.new(inv, "cp")) },
      Command.new("send", "[PEER] [PATH...] [-t DIR] [-a] [--delete] [-n] [-d|-w] [--json]", "Upload to PEER", 1, nil, group: Group::Files,
        notes: "Without PATH, sends this directory to the same place below the peer's home.\nA directory PATH ending in / copies its contents; without /, the directory itself.",
        flags: [Flag.new('t', "to", "DIR", "Destination directory on PEER (default: inbox)", Arg::RemotePath)] + TRANSFER, args: [Arg::Peer, Arg::LocalPath], peer: true,
        examples: ["sshbridge send photos/ -t Pictures", "sshbridge send     # this directory", "sshbridge send --delete -n   # preview a mirror", "sshbridge send -d mainframe big.iso"]) { |inv| CLI.send(inv.args.first, inv.args[1..], inv.value("to"), Transfer.new(inv, "send")) },
      Command.new("get", "[PEER] [PATH...] [-t DIR] [-a] [--delete] [-n] [-d|-w] [--json]", "Download from PEER", 1, nil, group: Group::Files,
        notes: "Without PATH, fetches the peer's copy of this directory (same place below its home).\nA directory PATH ending in / copies its contents; without /, the directory itself.",
        flags: [TO] + TRANSFER, args: [Arg::Peer, Arg::RemotePath], peer: true,
        examples: ["sshbridge get notes.txt", "sshbridge get     # this directory", "sshbridge get mainframe logs/ -t /tmp -d"]) { |inv| CLI.get(inv.args.first, inv.args[1..], inv.value("to"), Transfer.new(inv, "get")) },
      Command.new("clipboard", "push|pull [PEER]", "Push or pull clipboard files", 2, 2, group: Group::Files,
        notes: "push copies this clipboard's files to PEER; pull copies PEER's here.",
        args: [Arg::Choice], peer: true,
        actions: [Action.new("push", "[PEER]", [Arg::Peer, Arg::None]), Action.new("pull", "[PEER]", [Arg::Peer, Arg::None])],
        examples: ["sshbridge clipboard push", "sshbridge clipboard pull mainframe"]) { |inv| CLI.clipboard(inv.args[0], inv.args[1]) },
      Command.new("share", "[ACTION] [ARGS...]", "Sync a directory with peers", 0, nil, group: Group::Files,
        flags: [Flag.new('n', "name", "NAME", "Share name (default: directory name)"),
                Flag.new('m', "manual", nil, "Sync only on 'share sync' or peer sync"), JSON_],
        args: [Arg::Choice], default: "list",
        actions: [Action.new("list", "[--json]", [Arg::None]),
                  Action.new("add", "[-n NAME] [-m] [DIR] [PEER...]", [Arg::LocalPath, Arg::Peer]),
                  Action.new("remove", "[NAME] [PEER...]", [Arg::Share, Arg::Peer]),
                  Action.new("sync", "[NAME] [PEER]", [Arg::Share, Arg::Peer, Arg::None])],
        notes: "DIR defaults to this directory, PEER... to every paired peer, NAME to the share holding this directory\n(sync without one: every share).",
        examples: ["sshbridge share add     # this directory, every peer",
                   "sshbridge share add ~/src/proj mainframe     # then on mainframe: sshbridge share add ~/work/proj fedora-laptop",
                   "sshbridge share", "sshbridge share sync", "sshbridge share remove proj mainframe"]) { |inv| CLI.share(inv.args, inv.value("name"), inv.flag?("manual"), inv.flag?("json")) },
      Command.new("jobs", "[--json]", "List jobs", group: Group::Jobs, flags: [JSON_]) { |inv| CLI.jobs(inv.flag?("json")) },
      Command.new("watch", "[ID]", "Follow a job", 0, 1, group: Group::Jobs,
        notes: "Without ID: the newest active job, else the newest job.",
        args: [Arg::Job]) { |inv| CLI.watch(inv.args.first?) },
      Command.new("cancel", "[ID]", "Cancel a job", 0, 1, group: Group::Jobs,
        notes: "Without ID, on a terminal: the newest active job.",
        args: [Arg::Job]) { |inv| CLI.cancel(inv.args.first?) },
      Command.new("events", "[--json]", "Follow peers, jobs, shares and input", group: Group::Jobs,
        notes: "Prints the current state, then each topic again whenever it changes, until interrupted.\nWith --json, one object per line: {\"topic\": \"peers|jobs|shares|input\", \"data\": ...}.",
        flags: [JSON_],
        examples: ["sshbridge events", "sshbridge events --json | jq 'select(.topic == \"jobs\").data'"]) { |inv| CLI.events(inv.flag?("json")) },
      Command.new("input", "[ACTION] [--json] [PEER|local]", "Show or switch input target", 0, 2, group: Group::Input,
        flags: [JSON_], args: [Arg::Choice], default: "status",
        actions: [Action.new("status", "[--json]", [Arg::None]), Action.new("switch", "[--json] [PEER|local]", [Arg::Machine, Arg::None])],
        examples: ["sshbridge input", "sshbridge input switch mainframe", "sshbridge input switch local"]) { |inv| CLI.input(inv.args.first? || "status", inv.args[1]?, inv.flag?("json")) },
      Command.new("daemon", "", "Run the daemon in the foreground (the service does this)") { Daemon.new.run },
      Command.new("version", "", "Print the version (also: --version)") { puts VERSION },
      Command.new("peers", "[--json]", "List paired peers (same as: status --paired)",
        flags: [JSON_]) { |inv| CLI.status(true, inv.flag?("json")) },
      Command.new("relay", "", "Apply a relayed clipboard or notification event from stdin") { CLI.relay },
      Command.new("context", "", "Print the paired peers as context for a coding agent's session") { CLI.context },
      Command.new("input-sink", "", "Replay input a peer sends over ssh through local virtual devices") { Input::Sink.run },
      Command.new("__input", "", "Capture and route input (run by the daemon)") { Input::Worker.run },
      Command.new("__wallet", "KEYFILE", "Open KWallet with a PAM key (run by login on the peer)", 1, 1) { |inv| Machine.open_wallet(inv.args.first) },
      Command.new("__update", "[-f]", "Update this machine only, reading the sudo password from stdin (run by a peer over ssh)",
        flags: [FORCE]) { |inv| CLI.update_here(inv.flag?("force")) },
      Command.new("__install", "", "Install the newest release as root (run by the daemon through sudo for auto_update)") { Update.install_as_root },
      Command.new("__plugins", "", "Install or update the agent plugins here (run by a peer's update --plugins)") { puts Update.plugins },
      Command.new("__share", "ACTION NAME PEER", "Serve a share sync for PEER (run by the peer over ssh)", 3, 3) { |inv| CLI.share_tool(*inv.args.values_at(0, 1, 2)) },
      Command.new("__complete", "LINE", "Print completions for a command line", 1, 1, passthrough: 0) { |inv| puts Completion.candidates(inv.args.first).join('\n') },
    ]

    DOCK_TIMEOUT = 60

    WATCH_EVERY   = 1.second
    DEFAULT_LINES = 50

    def run(argv : Array(String)) : Nil
      if argv.empty? && Prompt.gum?
        argv = Menu.ask
        Menu.echo(argv)
      end
      name = argv.first? || "help"
      name = "help" if name.in?("-h", "--help")
      name = "version" if name == "--version"
      command = find(name)
      if command.nil?
        connect(name) if argv.size == 1 && Valid.name?(name) && PeerStore.load[name]?
        raise UsageError.new("unknown command '#{name}'.#{Format.suggest(name, visible.map(&.name) + PeerStore.load.peers.keys)}")
      end
      invocation = begin
        command.parse(argv[1..]? || [] of String)
      rescue ex : MissingArgument
        raise ex unless Prompt.gum?
        argv = Menu.fill(command, ex.args, ex.options)
        Menu.echo(argv)
        return run(argv)
      end
      if invocation
        command.call(invocation)
      else
        puts command.help(Format.color?)
      end
    rescue ex : UsageError
      usage_error(ex)
    rescue ex : Error | IO::Error | Socket::Error | File::Error
      STDERR.puts "sshbridge: #{ex.message}"
      exit 1
    end

    # Prints *ex* with the usage of its command and exits 2.
    private def usage_error(ex : UsageError) : NoReturn
      STDERR.puts "sshbridge: #{ex.message}"
      if command = ex.command.try { |name| find(name) }
        if ex.action || command.actions.empty?
          STDERR.puts "Usage: #{command.usage_line(ex.action)}"
        else
          command.actions.each_with_index do |action, index|
            STDERR.puts "#{index.zero? ? "Usage: " : "       "}#{command.usage_line(action.name)}"
          end
        end
        STDERR.puts "See: sshbridge help #{command.name}"
      else
        STDERR.puts "See: sshbridge help"
      end
      exit 2
    end

    def find(name : String) : Command?
      COMMANDS.find(&.name.==(name))
    end

    def visible : Array(Command)
      COMMANDS.reject(&.hidden?)
    end

    # The overview of all commands, or *name*'s help; *color* adds ANSI styles
    # and, on the overview, status icons.
    def help(name : String? = nil, color : Bool = false) : String
      if name
        command = find(name) || raise UsageError.new("unknown command '#{name}'.#{Format.suggest(name, visible.map(&.name))}", "help")
        return command.help(color)
      end
      width = visible.max_of(&.name.size)
      String.build do |io|
        io << Format.bold("sshbridge", color) << ' ' << VERSION
        io << indicators if color
        io << '\n' << Format.dim("LAN SSH bridge on top of OpenSSH", color) << "\n\n"
        io << Format.bold("Usage:", color) << " sshbridge COMMAND [ARGS]\n       sshbridge PEER          " << Format.dim("(shell on a paired peer)", color) << '\n'
        visible.group_by(&.group).each do |group, commands|
          io << '\n' << Format.bold("#{group}:", color) << '\n'
          commands.each do |command|
            io << "  " << Format.tint(command.name.ljust(width), :cyan, color) << "  " << command.summary
            command.default.try { |action| io << ' ' << Format.dim("(default: #{action})", color) }
            io << '\n'
          end
        end
        io << '\n' << Format.dim("PEER may be left out: it is then the only paired peer, or 'peer:' in config.yml.", color) << '\n'
        io << Format.dim("Run 'sshbridge help COMMAND' or 'sshbridge COMMAND --help' for options and examples.", color) << '\n'
      end
    end

    ROUTE_TINTS = {"lan" => :green, "tailnet" => :cyan}

    # Status icons after the version: update available, daemon down, peers by
    # route and active jobs.
    private def indicators : String
      status = Control.status?
      String.build do |io|
        Update.available.try { io << ' ' << Format.tint("↑", :yellow, true) }
        unless status
          io << ' ' << Format.tint("✗", :red, true)
          next
        end
        io << ' '
        status.peers.select(&.paired).each do |peer|
          icon = ROUTE_TINTS[peer.reach]?.try { |tint| Format.tint("●", tint, true) } || Format.tint("○", :dark_gray, true)
          io << ' ' << icon << ' ' << Format.dim(peer.name, true)
        end
        active = status.jobs.count(&.state.active?)
        io << "  " << Format.tint("⇅#{active}", :cyan, true) if active > 0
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
        raise UsageError.new("unexpected argument '#{target}'", "input", "status") if target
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

    def share(arguments : Array(String), name : String?, manual : Bool, json : Bool) : Nil
      args = arguments.dup
      action = find("share").not_nil!.find_action(args.first?) ? args.shift : "list"
      raise UsageError.new("--name and --manual only apply to add", "share", action) if action != "add" && (name || manual)
      case action
      when "list"
        raise UsageError.new("unexpected argument '#{args.first}'", "share", action) unless args.empty?
        share_list(json)
      when "add"
        dir = args.first? && !PeerStore.load[args.first]? ? args.shift : "."
        share_add(dir, args, name, manual)
      when "remove"
        share_remove(share_name(args) || raise(Error.new("#{Dir.current} is in no share; name one (sshbridge share)")), args)
      when "sync"
        target = share_name(args)
        raise UsageError.new("too many arguments", "share", action) if args.size > 1
        target ? share_sync(target, args.first?) : share_sync_all(args.first?)
      end
    end

    # Takes the share name off *args* when it names a share; else returns the
    # share holding the current directory, or nil.
    private def share_name(args : Array(String)) : String?
      shares = ShareStore.load
      return args.shift if args.first?.try { |word| shares[word]? }
      shares.containing(Path[Dir.current])
        .try(&.name)
    end

    # Runs one step of a peer's share sync; the peer calls it over ssh.
    def share_tool(action : String, name : String, peer : String) : Nil
      case action
      when "scan"   then puts ShareTree.scan(ShareStore.load.offered(name, peer).root).to_json
      when "digest" then puts ShareTree.digest(ShareStore.load.offered(name, peer).root, Array(String).from_json(STDIN)).to_json
      when "apply"  then ShareTree.apply(ShareStore.load.offered(name, peer).root, Edits.from_json(STDIN))
      when "sync"   then puts Control.request("share_run", name: name, peer: peer)
      when "offer"
        shares = ShareStore.load
        share, added = shares.accept(name, peer)
        if added
          shares.save
          Control.request("share_offer", name: name, peer: peer) rescue nil
        end
        puts share.path
      else
        raise UsageError.new("unknown action '#{action}'", "__share")
      end
    end

    private def share_list(json : Bool) : Nil
      reply = Control.request("share_list")
      return puts reply.strip if json
      shares = Array(ShareStatus).from_json(reply)
      return puts "No shares. Share a directory: sshbridge share add [DIR] [PEER...]" if shares.empty?
      now = Time.utc
      rows = shares.flat_map do |share|
        share.peers.map do |link|
          [share.name, share.path, share.live? ? "live" : "manual", link.peer, link.state,
           link.synced_at ? Format.ago(link.synced_at, now) : "never", link.error || link.last || ""]
        end
      end
      print Format.table(%w(SHARE PATH MODE PEER STATE SYNCED LAST), rows, nil, Format.color?)
      conflicts = shares.flat_map { |share| share.peers.flat_map(&.conflicts) }.uniq
      puts "
Conflict copies (keep one, delete the other):", conflicts.map { |path| "  #{path}" } unless conflicts.empty?
    end

    private def share_add(dir : String, names : Array(String), name : String?, manual : Bool) : Nil
      root = Path[dir].expand(home: true)
      raise Error.new("#{dir} is not a directory") unless Dir.exists?(root)
      name ||= root.basename.downcase
      unless Share::NAME.matches?(name)
        raise Error.new("invalid share name '#{name}'; use lowercase letters, digits, '.', '_' and '-', or pass --name")
      end
      paired = PeerStore.load
      peers = names.empty? ? paired.peers.keys : names.map { |peer| paired.fetch(peer).name }.uniq
      raise Error.new("no paired peers; pair first: sshbridge pair") if peers.empty?
      shares = ShareStore.load
      shares.overlapping(name, root).try { |other| raise Error.new("#{root} overlaps share '#{other.name}' (#{other.path})") }
      if existing = shares[name]?
        raise Error.new("share '#{name}' is #{existing.path}; pick another --name") unless existing.root == root
        peers = existing.peers | peers
      end
      shares[name] = Share.new(name, root.to_s, peers, !manual)
      shares.save
      reload
      me = Config.load.name
      puts "Sharing #{root} as '#{name}' with #{peers.join(", ")}#{manual ? " (manual sync)" : ""}"
      peers.each do |peer|
        puts "#{peer}: #{ShareSync.tool(peer, "offer", name, me).strip}"
      rescue ex : Error
        puts "#{peer}: not reached (#{ex.message}); it gets the share on the next sync"
      end
    end

    private def share_remove(name : String, names : Array(String)) : Nil
      shares = ShareStore.load
      share = shares.fetch(name)
      names.each do |peer|
        next if share.peers.includes?(peer)
        raise Error.new("share '#{name}' is not shared with #{peer} (peers: #{share.peers.join(", ")}).#{Format.suggest(peer, share.peers)}")
      end
      gone = names.empty? ? share.peers : names
      remaining = share.peers - gone
      remaining.empty? ? shares.delete(name) : (shares[name] = share.with_peers(remaining))
      shares.save
      gone.each { |peer| File.delete?(Paths.share_base(name, peer)) }
      reload
      puts "Stopped sharing '#{name}' with #{gone.join(", ")}; the files stay in #{share.path}"
    end

    private def share_sync(name : String, peer : String?) : Nil
      results = Hash(String, String).from_json(Control.request("share_sync", name: name, peer: peer))
      results.each { |target, result| puts "#{target}: #{result}" }
      exit 1 if results.values.any?(&.starts_with?("failed"))
    end

    # Syncs every share (with *peer* only, when given) and prints one line
    # per share and peer.
    private def share_sync_all(peer : String?) : Nil
      shares = ShareStore.load.shares.values
      shares.select!(&.peers.includes?(peer)) if peer
      return puts "No shares to sync." if shares.empty?
      failed = false
      shares.each do |share|
        results = Hash(String, String).from_json(Control.request("share_sync", name: share.name, peer: peer))
        results.each do |target, result|
          puts "#{share.name} with #{target}: #{result}"
          failed ||= result.starts_with?("failed")
        end
      end
      exit 1 if failed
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

    def update(force : Bool, plugins : Bool = false) : Nil
      ensure_idle(force)
      Update.run
      return unless plugins
      puts "Plugins #{Update.plugins}"
      puts "Restart agent sessions or run /reload-plugins to load the plugins."
    end

    # Updates this machine for a peer's `update`; without a terminal the
    # first stdin line is the sudo password.
    def update_here(force : Bool) : Nil
      ensure_idle(force)
      if !STDIN.tty? && (password = STDIN.gets)
        Askpass.feed(password)
      end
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

    # Opens a shell on *name*, in the peer's copy of the current directory when
    # it has one.
    def connect(name : String) : NoReturn
      PeerStore.load.fetch(name)
      if dir = SSH.here
        Process.exec("ssh", SSH.args("-t", "--", name, "cd #{SSH.word("~/#{dir}")} 2>/dev/null; exec \"$SHELL\" -l"))
      end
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

    def run_remote(name : String, command : Array(String), detach : Bool, json : Bool = false, label : String? = nil) : Nil
      PeerStore.load.fetch(name)
      raise UsageError.new("--json needs --detach", "run") if json && !detach
      raise UsageError.new("--label needs --detach", "run") if label && !detach
      return queue(Job.remote(name, command, label), false, json) if detach
      tty = STDIN.tty? && STDOUT.tty? ? "-t" : "-T"
      Process.exec("ssh", SSH.args(tty, "--", name, SSH.command(command)))
    end

    def dock(args : Array(String), timeout : String?) : Nil
      action = find("dock").not_nil!.find_action(args.first) ? args.shift : "open"
      name = args.shift? || raise UsageError.new("missing argument", "dock", action)
      raise UsageError.new("missing CMD", "dock", action) if action == "run" && args.empty?
      raise UsageError.new("too many arguments", "dock", action) if action != "run" && args.size > (action == "open" ? 1 : 0)
      PeerStore.load.fetch(name)
      case action
      when "open"      then puts "dock #{args.first?.try { |dir| Dock.open(name, dir) } || Dock.open(name, SSH.here.try { |dir| "~/#{dir}" }, required: false)}: #{name}"
      when "run"       then exit Dock.run(name, args, seconds(timeout))
      when "read"      then print Dock.read(name)
      when "interrupt" then Dock.interrupt(name)
      else                  Dock.close(name)
      end
    end

    # How a send, get or cp runs, from its flags.
    record Transfer, wait : Bool, json : Bool, all : Bool, delete : Bool, dry_run : Bool do
      def self.new(invocation : Invocation, command : String) : self
        dry_run = invocation.flag?("dry-run")
        json = invocation.flag?("json")
        raise UsageError.new("--dry-run lists file names; drop --json", command) if dry_run && json
        new(CLI.follow?(invocation), json, invocation.flag?("all"), invocation.flag?("delete"), dry_run)
      end
    end

    # scp-style copy: exactly one side is PEER:PATH.
    def copy(args : Array(String), transfer : Transfer) : Nil
      plan = Copy.parse(args)
      if plan.kind.send?
        send(plan.peer, plan.paths, plan.destination, transfer, plan.named?)
      else
        get(plan.peer, plan.paths, plan.destination, transfer, plan.named?)
      end
    end

    # Whether a transfer blocks until done: `--wait`, or a terminal without
    # `--detach`.
    def follow?(invocation : Invocation) : Bool
      invocation.flag?("wait") || (!invocation.flag?("detach") && STDOUT.tty?)
    end

    # Without *paths*, sends the current directory to the same place on *name*.
    # *named*: the destination names the copy itself (see `Copy::Plan`).
    def send(name : String, paths : Array(String), to : String?, transfer : Transfer, named : Bool = false) : Nil
      PeerStore.load.fetch(name)
      if paths.empty?
        here = mirrored("send")
        paths = [Dir.current]
        parent = Path[here].parent.to_s
        to ||= parent == "." ? "~" : "~/#{parent}"
      end
      paths.each { |path| raise Error.new("#{path}: no such file or directory") unless File.exists?(path) }
      submit(Job.transfer(Job::Kind::Send, name, paths.map { |path| absolute(path) }, SSH.remote_path(to || Config.load.inbox),
        transfer.all, transfer.delete, named), transfer)
    end

    # Without *paths*, fetches *name*'s copy of the current directory into it.
    def get(name : String, paths : Array(String), to : String?, transfer : Transfer, named : Bool = false) : Nil
      PeerStore.load.fetch(name)
      if paths.empty?
        paths = ["~/#{mirrored("get")}"]
        to ||= Path[Dir.current].parent.to_s
      end
      destination = to ? absolute(to) : (Path.home / Config.load.inbox).to_s
      submit(Job.transfer(Job::Kind::Get, name, paths.map { |path| SSH.remote_path(path) }, destination,
        transfer.all, transfer.delete, named), transfer)
    end

    # Queues *job*, or with `--dry-run` lists what it would change.
    private def submit(job : Job, transfer : Transfer) : Nil
      transfer.dry_run ? dry_run(job) : queue(job, transfer.wait, transfer.json)
    end

    # Runs *job*'s rsync here with `--dry-run`, printing each path it would
    # copy and `deleting PATH` for each it would delete.
    private def dry_run(job : Job) : NoReturn
      file = File.tempfile("sshbridge-exclude")
      file.close
      status = begin
        excludes = job.all ? nil : Ignored.write(job, Path[file.path])
        argv = job.argv(excludes, compress: false, dry_run: true)
        Process.run(argv.first, argv[1..], output: STDOUT, error: STDERR)
      rescue ex : Ignored::Failed
        raise Error.new(ex.message || "cannot reach #{job.peer}")
      ensure
        file.delete
      end
      STDERR.puts job.ignored.lchop(", ") unless job.ignored.empty?
      exit status.exit_code? || 1
    end

    def jobs(json : Bool) : Nil
      reply = Control.request("jobs")
      return puts reply.strip if json
      jobs = Array(Job).from_json(reply)
      return puts "no jobs" if jobs.empty?
      now = Time.utc
      print Format.table(%w(ID STATE JOB PROGRESS), jobs.map { |job| [job.id.to_s, job.state.to_s.downcase, job.label, job.detail(now)] }, color: Format.color?)
    end

    # Follows the daemon's events; without *json*, prints one line per peer,
    # job, share and input target that changed.
    def events(json : Bool) : NoReturn
      shown = {} of String => String
      Control.events do |line|
        if json
          puts line
        else
          event_lines(JSON.parse(line)).each do |key, text|
            puts text unless shown[key]? == text
            shown[key] = text
          end
        end
        STDOUT.flush
      end
    end

    # The lines describing *event*, by what each is about.
    def event_lines(event : JSON::Any) : Hash(String, String)
      topic, data = event["topic"].as_s, event["data"]
      lines = {} of String => String
      case topic
      when "peers"
        Array(PeerEvent).from_json(data.to_json).each do |peer|
          lines["peer #{peer.name}"] = "peer #{peer.name}: #{peer.route || "offline"}#{peer.error.try { |error| " (#{error})" }}"
        end
      when "jobs"
        Array(JobEvent).from_json(data.to_json).each do |job|
          detail = job.outcome || job.percent.try { |percent| "#{percent}%" }
          lines["job #{job.id}"] = "job #{job.id}: #{job.state.to_s.downcase}, #{job.label}#{detail.presence.try { |text| " (#{text})" }}"
        end
      when "shares"
        Array(ShareStatus).from_json(data.to_json).each do |share|
          share.peers.each do |link|
            key = "share #{share.name} with #{link.peer}"
            lines[key] = "#{key}: #{link.state}#{link.error.try { |error| " (#{error})" }}"
          end
        end
      when "input"
        data.as_h?.try(&.["active"]?).try { |active| lines["input"] = "input: #{active.as_s}" }
      end
      lines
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
      raise UsageError.new("missing job ID (needed without a terminal; see: sshbridge jobs)", "cancel") unless id || STDIN.tty?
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
        status = Process.run("#{editor} \"${@}\"", [path.to_s], shell: true, input: :inherit, output: :inherit, error: :inherit)
        raise Error.new("#{editor} exited with status #{status.exit_code}") unless status.success?
        begin
          Config.load
          break
        rescue ex : Error
          STDERR.puts "sshbridge: #{ex.message}"
          raise Error.new("#{path} left invalid; the daemon keeps its old settings until fixed") unless Prompt.confirm("Edit again?", default: true)
        end
      end
      puts "#{path}: ok"
      return unless Service.installed? && Control.ping
      Service.restart if Prompt.confirm("Restart the daemon to apply?", default: true)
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

    # Submits *job*; with *json* prints the reply, or with *wait* too the
    # finished job, exiting like `watch`.
    private def queue(job : Job, wait : Bool, json : Bool = false) : Nil
      reply = JSON.parse(Control.request("submit", job: job.to_json))
      job = Job.from_json(reply["job"].to_json)
      queued = reply["queued"].as_bool
      # Ctrl-C while following cancels the job this command queued; a job
      # someone else queued keeps running.
      on_interrupt(job.id, cancel: queued) if wait
      if json
        return puts reply.to_json unless wait
        while job.state.active?
          sleep WATCH_EVERY
          job = fetch_job(job.id)
        end
        puts job.to_json
        exit job.state.done? ? 0 : (job.exit_code.try { |code| code > 0 ? code : nil } || 1)
      end
      return watch(job.id.to_s) if wait
      puts queued ? "job #{job.id} queued: #{job.label}" : "job #{job.id} already #{job.state.to_s.downcase}: #{job.label}"
      puts "follow: sshbridge watch #{job.id}   stop: sshbridge cancel #{job.id}"
    end

    private def on_interrupt(id : Int32, cancel : Bool) : Nil
      Signal::INT.trap do
        print "\r\e[K" if STDOUT.tty?
        if cancel
          begin
            Control.request("cancel", id: id)
            STDERR.puts "sshbridge: job #{id} cancelled"
          rescue ex : Error
            STDERR.puts "sshbridge: #{ex.message}"
          end
        else
          STDERR.puts "sshbridge: job #{id} keeps running; stop: sshbridge cancel #{id}"
        end
        exit 130
      end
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
    # The current directory below home, which `send` and `get` mirror.
    private def mirrored(command : String) : String
      SSH.here || raise UsageError.new("missing PATH (the current directory is not below home)", command)
    end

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

    # Prints one line per paired peer for a coding agent's prompt, with
    # the peer's sshbridge version when it differs, plus a line when a newer
    # release exists; prints nothing otherwise so it adds no noise.
    def context : Nil
      text = context_text
      puts text unless text.empty?
    end

    private def context_text : String
      String.build do |io|
        peers = PeerStore.load.values
        unless peers.empty?
          live = begin
            Control.status.peers.to_h { |peer| {peer.name, peer} }
          rescue Error
            {} of String => PeerStatus
          end
          now = Time.utc
          io << "sshbridge peers paired with this machine (use the sshbridge skill to run commands or copy files there):\n"
          peers.each do |peer|
            state = live[peer.name]?
            io << "- #{peer.name}: #{peer.user}@#{peer.address}, #{state ? route(state, now) : "daemon not running"}"
            version = state.try(&.version)
            io << ", runs sshbridge #{version} (this machine #{VERSION})" if version && version != VERSION
            io << '\n'
          end
        end
        if latest = Update.available
          io << "sshbridge #{VERSION} is installed; #{latest} is available. Tell the user to run: sshbridge update\n"
        end
      end.chomp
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
      Prompt.confirm("Same code on #{name}?", default: false)
    end

    private def reload : Nil
      Control.request("reload")
    rescue Error
      puts "Daemon not running; start it: sshbridge enable"
    end
  end
end
