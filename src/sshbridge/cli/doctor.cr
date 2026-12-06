require "colorize"

module SSHBridge
  # :nodoc:
  #
  # `sshbridge doctor`: one pass over everything the bridge depends on, each
  # line with a verdict and, when not ok, the command that fixes it.
  module Doctor
    extend self

    enum Level
      Ok
      Warn
      Fail
    end

    record Check, level : Level, label : String, detail : String, hint : String? = nil

    PEER_TIMEOUT =  5
    LABEL        = 12
    TINT         = {Level::Ok => :green, Level::Warn => :yellow, Level::Fail => :red}

    # Prints every check as it completes; returns false when any failed.
    def run(color : Bool) : Bool
      failed = false
      width = label_width
      checks do |check|
        failed ||= check.level.fail?
        report(check, color, width)
      end
      puts
      puts failed ? "Some checks failed; fix them in order, the first often causes the rest." : "All essential checks passed."
      !failed
    end

    def checks(& : Check ->) : Nil
      config = begin
        Config.load
      rescue ex : Error
        yield Check.new(:fail, "config", ex.message.to_s, "sshbridge config edit")
        nil
      end
      yield Check.new(:ok, "config", Paths.config_file.to_s) if config
      yield key
      yield include_line
      yield service
      yield daemon
      yield sshd
      yield firewall(config) if config
      yield tailnet
      yield kitty if ENV["KITTY_WINDOW_ID"]?
      yield clipboard if config.try(&.clipboard)
      config.try(&.input).try { |input| yield self.input(input) }
      peers.each { |check| yield check }
    end

    private def key : Check
      return Check.new(:ok, "key", Paths.identity.to_s) if File.exists?(Paths.identity)
      Check.new(:warn, "key", "#{Paths.identity} missing; created on the first pairing", "sshbridge pair")
    end

    private def include_line : Check
      line = "Include #{Paths.ssh_config}"
      if Files.lines(Paths.user_ssh_config).any?(&.strip.==(line))
        Check.new(:ok, "ssh config", "#{Paths.user_ssh_config} includes the bridge hosts")
      else
        Check.new(:warn, "ssh config", "#{Paths.user_ssh_config} lacks '#{line}'; plain 'ssh PEER' will not work", "sshbridge pair (adds it)")
      end
    end

    private def service : Check
      return Check.new(:fail, "service", "#{Service::UNIT} not installed", "sshbridge enable") unless Service.installed?
      state = Service.state
      enabled = Service.enabled? ? "enabled" : "not enabled at login"
      return Check.new(:ok, "service", "#{state}, #{enabled}") if state == "active"
      Check.new(:fail, "service", "#{Service::UNIT} is #{state}", "sshbridge logs, then: sshbridge restart")
    end

    private def daemon : Check
      return Check.new(:ok, "daemon", "answers on #{Paths.control_socket}") if Control.ping
      Check.new(:fail, "daemon", "no answer on #{Paths.control_socket}", "sshbridge logs")
    end

    private def sshd : Check
      state = Service.sshd_state
      return Check.new(:ok, "sshd", state) if state.starts_with?("active")
      Check.new(:fail, "sshd", state, "sshbridge enable")
    end

    private def firewall(config : Config) : Check
      case Service.firewall_open?(config)
      when nil  then Check.new(:ok, "firewall", "no firewalld or ufw active")
      when true then Check.new(:ok, "firewall", "#{Service.firewall} allows ports #{config.discovery_port}, #{config.pair_port} and #{config.ssh_port}")
      else           Check.new(:fail, "firewall", "#{Service.firewall} blocks the bridge's ports", "sshbridge enable")
      end
    end

    private def tailnet : Check
      if address = Tailnet.address
        Check.new(:ok, "tailscale", address)
      else
        Check.new(:warn, "tailscale", "not running; peers are reachable on the LAN only", "tailscale up (optional)")
      end
    end

    private def clipboard : Check
      return Check.new(:ok, "clipboard", "text, images and files") if Clipboard.available?
      Check.new(:warn, "clipboard", "wl-clipboard is missing; only text is relayed",
        "install wl-clipboard (pacman -S / dnf install / apt install wl-clipboard)")
    end

    private def input(config : Input::Config) : Check
      user = Paths.username
      unless Input::Setup.installed? && Input::Setup.member?
        return Check.new(:fail, "input", "no access to input devices and #{Input::Setup::UINPUT}", "sshbridge enable")
      end
      unless Input::Setup.active?
        return Check.new(:fail, "input", "#{user} joined the #{Input::Setup::GROUP} group after logging in", "log out and back in, then: sshbridge restart")
      end
      if tool = Input::Setup.conflict
        return Check.new(:warn, "input", "#{tool} is running and grabs the same devices", "stop #{tool}")
      end
      unless config.edges.empty?
        if problem = Input::Edge.problem
          return Check.new(:warn, "input", "screen edges do not work: #{problem}", "switch with the hotkey #{config.hotkey}")
        end
        return Check.new(:ok, "input", "hotkey #{config.hotkey}, screen edges #{config.edges.join(", ") { |peer, side| "#{peer} #{side.to_s.downcase}" }}")
      end
      Check.new(:ok, "input", "hotkey #{config.hotkey}")
    end

    private def kitty : Check
      return Check.new(:ok, "kitty", "remote control on #{Dock.socket}") if Dock.socket
      Check.new(:warn, "kitty", "remote control is off; sshbridge dock will not work",
        "add 'allow_remote_control yes' and 'listen_on unix:${XDG_RUNTIME_DIR}/kitty' to kitty.conf, restart kitty")
    end

    # Logs into every paired peer in parallel with a no-op command.
    private def peers : Array(Check)
      peers = PeerStore.load.values
      return [Check.new(:warn, "peers", "none paired", "sshbridge pair")] if peers.empty?
      channel = Channel({Int32, Check}).new
      peers.each_with_index do |peer, index|
        spawn { channel.send({index, probe(peer)}) }
      end
      results = Array(Check?).new(peers.size, nil)
      peers.size.times do
        index, check = channel.receive
        results[index] = check
      end
      results.compact
    end

    private def probe(peer : Peer) : Check
      label = "peer #{peer.name}"
      error = IO::Memory.new
      args = SSH.args("-o", "BatchMode=yes", "-o", "ConnectTimeout=#{PEER_TIMEOUT}", "--", peer.name, "true")
      status = Process.run("ssh", args, input: :close, output: :close, error: error)
      return Check.new(:ok, label, "ssh login works (#{peer.user}@#{peer.host})") if status.success?
      reason = error.to_s.lines.reject(&.blank?).last?.try(&.strip) || "ssh exited with status #{status.exit_code}"
      Check.new(:fail, label, reason, "sshbridge status; on #{peer.name}: sshbridge doctor")
    rescue ex : File::Error | IO::Error
      Check.new(:fail, label || "peer", ex.message.to_s)
    end

    # Wide enough for "peer NAME" of the longest paired name.
    private def label_width : Int32
      PeerStore.load.peers.keys.max_of?(&.size).try { |size| Math.max(LABEL, size + 5) } || LABEL
    rescue Error
      LABEL
    end

    private def report(check : Check, color : Bool, width : Int32) : Nil
      verdict = check.level.fail? ? "FAIL" : check.level.to_s.downcase
      tag = verdict.ljust(4)
      tag = tag.colorize(TINT[check.level]).to_s if color
      puts "#{tag}  #{check.label.ljust(width)}  #{check.detail}"
      check.hint.try { |hint| puts "#{" " * (width + 6)}  → #{hint}" } unless check.level.ok?
    end
  end
end
