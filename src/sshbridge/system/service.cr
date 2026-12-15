module SSHBridge
  # :nodoc:
  #
  # System integration: the systemd user unit, sshd, the firewall and linger.
  # `enable` and `disable` are lists of `Step`s; each step knows whether it is
  # already done, so both commands are safe to rerun.
  module Service
    extend self

    UNIT       = "sshbridge.service"
    SSHD_UNITS = %w(sshd.service ssh.service)

    # One idempotent change. Root steps run their commands through sudo after a
    # single confirmation covering all of them.
    class Step
      getter label : String
      getter commands : Array(Array(String))
      getter? root : Bool

      def initialize(@label, @commands, @root = false, @before : (-> Nil)? = nil, @after : (-> Nil)? = nil, &@done : -> Bool)
      end

      def done? : Bool
        @done.call
      end

      def shell_lines : Array(String)
        @commands.map { |command| ((root? ? ["sudo"] : [] of String) + command).join(' ') }
      end

      def apply : Nil
        @before.try &.call
        @commands.each { |command| Service.execute(command, root?) }
        @after.try &.call
      end
    end

    # Installs and starts everything sshbridge needs; *linger* keeps the
    # daemon running while logged out. With *input*, or an input section in
    # *config*, also gives the user access to input devices and /dev/uinput.
    def enable(config : Config, linger : Bool, input : Bool = false) : Nil
      input ||= !config.input.nil?
      steps = input ? Input::Setup.steps : [] of Step
      steps.concat([unit_step, sshd_step, open_firewall_step(config)].compact)
      steps << linger_step if linger
      steps << auto_update_step if config.auto_update
      apply(steps)
      if input && Input::Setup.member? && !Input::Setup.active?
        puts "Log out and back in (or reboot) so #{Input::Setup::GROUP} membership applies, then run: sshbridge restart"
      end
    end

    # Stops and removes the unit, closes the discovery and pairing ports and
    # removes the input device rule.
    def disable(config : Config) : Nil
      apply([remove_unit_step, close_firewall_step(config), Input::Setup.remove_step, remove_auto_update_step].compact)
      if Input::Setup.member?
        puts "#{Paths.username} stays in the #{Input::Setup::GROUP} group; remove it with: sudo gpasswd -d #{Paths.username} #{Input::Setup::GROUP}"
      end
    end

    START_TIMEOUT = 5.seconds

    # Restarts the unit and waits until the daemon answers on its control
    # socket; raises with the recent log when it does not come up.
    def restart : Nil
      raise Error.new("service not installed; run: sshbridge enable") unless installed?
      execute(["systemctl", "--user", "restart", UNIT], false)
      deadline = Time.instant + START_TIMEOUT
      until Control.ping
        state = state()
        raise Error.new("#{UNIT} failed to start (#{state}).#{log_excerpt}") if state.in?("failed", "inactive")
        raise Error.new("#{UNIT} is #{state} but the daemon is not answering after #{START_TIMEOUT.total_seconds.to_i}s.#{log_excerpt}") if Time.instant > deadline
        sleep 200.milliseconds
      end
      puts "Restarted #{UNIT}; daemon is up"
    end

    def installed? : Bool
      File.exists?(Paths.user_unit)
    end

    # The unit's `systemctl is-active` state ("active", "failed", ...).
    def state : String
      systemctl_user("is-active", UNIT).presence || "unknown"
    end

    # Explains why the control socket is unreachable, with the next step.
    def daemon_down(reason : String?) : String
      return "daemon not running: the service is not installed. Start it: sshbridge enable" unless installed?
      state = state()
      if state.in?("active", "activating", "reloading")
        "daemon not reachable (#{reason}) although #{UNIT} is #{state}; it may still be starting. See: sshbridge logs"
      else
        "daemon not running (#{UNIT} is #{state}).#{log_excerpt}\nFix the cause, then: sshbridge restart"
      end
    end

    # Replaces this process with journalctl showing the unit's log.
    def logs(lines : Int32, follow : Bool) : NoReturn
      args = ["--user", "-u", UNIT, "-n", lines.to_s, "--no-pager"]
      args << "-f" if follow
      Process.exec("journalctl", args)
    end

    # Returns whether the firewall allows the bridge's ports, or nil when no
    # supported firewall is active.
    def firewall_open?(config : Config) : Bool?
      open_firewall_step(config).try(&.done?)
    end

    # The active firewall backend: "firewalld", "ufw" or nil.
    def firewall : String?
      return "firewalld" if systemctl("is-active", "firewalld.service") == "active"
      return "ufw" if systemctl("is-active", "ufw.service") == "active"
    end

    private def log_excerpt(lines = 5) : String
      log = capture("journalctl", ["--user", "-u", UNIT, "-n", lines.to_s, "-o", "cat", "--no-pager"])
      return "" if log.empty?
      "\nLast log lines:\n" + log.lines.map { |line| "  #{line}" }.join('\n') + "\nFull log: sshbridge logs"
    end

    def enabled? : Bool
      systemctl_user("is-enabled", UNIT) == "enabled"
    end

    # "active, enabled" style summary of the OpenSSH server.
    def sshd_state : String
      unit = sshd_unit
      return "not installed" unless unit
      "#{systemctl("is-active", unit)}, #{systemctl("is-enabled", unit)}"
    end

    def unit_content : String
      <<-UNIT
        [Unit]
        Description=sshbridge LAN SSH bridge

        [Service]
        Type=simple
        ExecStart=#{Process.executable_path || "/usr/local/bin/sshbridge"} daemon
        Restart=on-failure
        RestartSec=5

        [Install]
        WantedBy=default.target

        UNIT
    end

    def execute(command : Array(String), root : Bool) : Nil
      argv = root ? Askpass.sudo + command : command
      status = Process.run(argv.first, argv[1..], input: :inherit, output: :inherit, error: :inherit)
      raise Error.new("'#{argv.join(' ')}' failed (exit #{status.exit_code})") unless status.success?
    rescue ex : File::NotFoundError | IO::Error
      raise Error.new("cannot run #{argv.try(&.first) || command.first}: #{ex.message}")
    end

    private def apply(steps : Array(Step)) : Nil
      finished, pending = steps.partition(&.done?)
      finished.each { |step| puts "ok        #{step.label}" }
      root = pending.select(&.root?)
      unless root.empty? || confirm_root(root)
        root.each { |step| puts "skipped   #{step.label}" }
        pending -= root
      end
      pending.each do |step|
        step.apply
        puts "done      #{step.label}"
      end
    end

    # Asks y/N on a terminal. Without one, the sudo password dialog is the
    # confirmation; with no dialog helper the steps are skipped.
    private def confirm_root(steps : Array(Step)) : Bool
      puts "These steps need root:"
      steps.each { |step| step.shell_lines.each { |line| puts "  #{line}" } }
      if Askpass.needed?
        return true.tap { puts "Asking for the sudo password in a dialog" } if Askpass.prepare
        puts "No terminal and no password dialog helper (install ksshaskpass); run this in a terminal"
        return false
      end
      print "Run them with sudo? [y/N] "
      STDOUT.flush
      STDIN.gets.try(&.strip.downcase).in?("y", "yes")
    end

    private def unit_step : Step
      Step.new(
        "sshbridge user service (#{Paths.user_unit})",
        [%w(systemctl --user daemon-reload), ["systemctl", "--user", "enable", UNIT], ["systemctl", "--user", "restart", UNIT]],
        before: -> { Files.write(Paths.user_unit, unit_content, 0o644) },
      ) do
        File.exists?(Paths.user_unit) && File.read(Paths.user_unit) == unit_content &&
          enabled? && systemctl_user("is-active", UNIT) == "active"
      end
    end

    private def remove_unit_step : Step
      Step.new(
        "remove sshbridge user service",
        [["systemctl", "--user", "disable", "--now", UNIT]],
        after: -> {
          File.delete?(Paths.user_unit)
          execute(%w(systemctl --user daemon-reload), false)
        },
      ) { !File.exists?(Paths.user_unit) }
    end

    private def sshd_step : Step
      unit = sshd_unit || raise Error.new("OpenSSH server not installed (package openssh or openssh-server)")
      Step.new("OpenSSH server (#{unit})", [["systemctl", "enable", "--now", unit]], root: true) do
        systemctl("is-active", unit) == "active" && systemctl("is-enabled", unit) == "enabled"
      end
    end

    # Installs `Update::SUDOERS`, checked by visudo first.
    private def auto_update_step : Step
      Update.check_root_owned
      rule = Update.sudoers_rule
      staged = Paths.runtime_dir / "sudoers"
      target = Update::SUDOERS.to_s
      Step.new(
        "automatic updates (#{target})",
        [["visudo", "-cqf", staged.to_s], ["install", "-m", "440", "-o", "root", "-g", "root", staged.to_s, target]],
        root: true,
        before: -> { Files.write(staged, rule, 0o644) },
        after: -> {
          File.delete?(staged)
          Files.write(Paths.sudoers_stamp, rule, 0o644)
        },
      ) { Update.unattended? }
    end

    private def remove_auto_update_step : Step?
      return unless File.exists?(Paths.sudoers_stamp)
      Step.new(
        "remove automatic updates (#{Update::SUDOERS})",
        [["rm", "-f", Update::SUDOERS.to_s]],
        root: true,
        after: -> { File.delete?(Paths.sudoers_stamp); nil },
      ) { false }
    end

    private def linger_step : Step
      user = Paths.username
      Step.new("keep running while logged out (linger)", [["loginctl", "enable-linger", user]]) do
        capture("loginctl", ["show-user", user, "-p", "Linger", "--value"]) == "yes"
      end
    end

    # Ports to open: sshd, discovery, pairing. Only the last two are closed again.
    private def ports(config : Config, ssh : Bool) : Array(String)
      ports = ["#{config.discovery_port}/udp", "#{config.pair_port}/tcp"]
      ssh ? ["#{config.ssh_port}/tcp"] + ports : ports
    end

    private def open_firewall_step(config : Config) : Step?
      case firewall
      when "firewalld"
        open = ports(config, ssh: true)
        Step.new(
          "firewalld: allow #{open.join(", ")}",
          [["firewall-cmd", "--permanent"] + open.map { |port| "--add-port=#{port}" }, %w(firewall-cmd --reload)],
          root: true,
          after: -> { Files.write(Paths.firewall_stamp, "firewalld\n") },
        ) { open.all? { |port| firewalld_open?(port) } }
      when "ufw"
        open = ports(config, ssh: true)
        Step.new(
          "ufw: allow #{open.join(", ")}",
          open.map { |port| ["ufw", "allow", port] },
          root: true,
          after: -> { Files.write(Paths.firewall_stamp, "ufw\n") },
        ) { stamp == "ufw" } # ufw rules are unreadable without root
      end
    end

    private def close_firewall_step(config : Config) : Step?
      backend = stamp
      return unless backend
      close = ports(config, ssh: false)
      commands = case backend
                 when "firewalld"
                   [["firewall-cmd", "--permanent"] + close.map { |port| "--remove-port=#{port}" }, %w(firewall-cmd --reload)]
                 else
                   close.map { |port| ["ufw", "delete", "allow", port] }
                 end
      Step.new(
        "#{backend}: close #{close.join(", ")}",
        commands,
        root: true,
        after: -> { File.delete?(Paths.firewall_stamp); nil },
      ) { false }
    end

    private def firewalld_open?(port : String) : Bool
      capture("firewall-cmd", ["--permanent", "--query-port=#{port}"]) == "yes" &&
        capture("firewall-cmd", ["--query-port=#{port}"]) == "yes"
    end

    private def stamp : String?
      File.exists?(Paths.firewall_stamp) ? File.read(Paths.firewall_stamp).strip.presence : nil
    end

    private def sshd_unit : String?
      SSHD_UNITS.find { |unit| systemctl("show", "-p", "LoadState", "--value", unit) == "loaded" }
    end

    private def systemctl(*args : String) : String
      capture("systemctl", args.to_a)
    end

    private def systemctl_user(*args : String) : String
      capture("systemctl", ["--user"] + args.to_a)
    end

    private def capture(command : String, args : Array(String)) : String
      output = IO::Memory.new
      Process.run(command, args, output: output, error: Process::Redirect::Close)
      output.to_s.strip
    rescue File::NotFoundError | IO::Error
      ""
    end
  end
end
