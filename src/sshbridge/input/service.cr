module SSHBridge::Input
  # :nodoc:
  #
  # `enable`, `disable`, `restart` and `logs`: the systemd user service and the
  # root setup that gives the user access to input devices and /dev/uinput.
  module Service
    UNIT       = "peerinput.service"
    UDEV_RULE  = "/etc/udev/rules.d/70-peerinput.rules"
    MODULES    = "/etc/modules-load.d/peerinput.conf"
    GROUP      = "input"
    UINPUT     = "/dev/uinput"
    RULE       = %(KERNEL=="uinput", SUBSYSTEM=="misc", MODE="0660", GROUP="input", OPTIONS+="static_node=uinput"\n)
    START_WAIT = 5.seconds

    class Step
      getter label : String

      def initialize(@label : String, @commands : Array(Array(String)), @root = false, @before : (-> Nil)? = nil, &@done : -> Bool)
      end

      def root? : Bool
        @root
      end

      def done? : Bool
        @done.call
      end

      def lines : Array(String)
        @commands.map { |command| (@root ? ["sudo"] + command : command).join(" ") }
      end

      def apply : Nil
        @before.try(&.call)
        @commands.each { |command| Service.execute(@root ? ["sudo"] + command : command) }
      end
    end

    def self.enable : Nil
      apply(setup_steps + [unit_step])
      unless groups.includes?(GROUP)
        puts "Log out and back in (or reboot) so #{GROUP} membership applies, then run: peerinput restart"
      end
    end

    def self.disable : Nil
      steps = [
        Step.new("stop and remove #{UNIT}", [["systemctl", "--user", "disable", "--now", UNIT]]) { !File.exists?(Paths.unit_file) },
        Step.new("remove #{UDEV_RULE} and #{MODULES}", [["rm", "-f", UDEV_RULE, MODULES]], root: true) { !File.exists?(UDEV_RULE) && !File.exists?(MODULES) },
      ]
      apply(steps)
      File.delete?(Paths.unit_file)
      execute(["systemctl", "--user", "daemon-reload"])
      puts "Membership of the #{GROUP} group stays; remove it with: sudo gpasswd -d #{user} #{GROUP}"
    end

    def self.restart : Nil
      raise Error.new("service not installed; run: peerinput enable") unless File.exists?(Paths.unit_file)
      execute(["systemctl", "--user", "restart", UNIT])
      deadline = Time.instant + START_WAIT
      until Control.alive?
        state = unit_state
        if state.in?("failed", "inactive") || Time.instant > deadline
          raise Error.new("#{UNIT} failed to start (#{state}).#{log_excerpt}")
        end
        sleep 200.milliseconds
      end
      puts "Restarted #{UNIT}; daemon is up"
    end

    def self.logs(lines : Int32, follow : Bool) : NoReturn
      args = ["--user", "-u", UNIT, "-n", lines.to_s, "--no-pager"]
      args << "-f" if follow
      Process.exec("journalctl", args)
    rescue ex : File::Error
      raise Error.new("cannot run journalctl: #{ex.message}")
    end

    # The message for a daemon that does not answer, naming the next command.
    def self.daemon_down(reason : String?) : String
      return "daemon not installed; run: peerinput enable" unless File.exists?(Paths.unit_file)
      state = unit_state
      return "daemon not running (#{state}); run: peerinput restart#{log_excerpt}" unless state == "active"
      "daemon not answering (#{reason}); see: peerinput logs"
    end

    def self.execute(command : Array(String)) : Nil
      status = Process.run(command[0], command[1..], input: :inherit, output: :inherit, error: :inherit)
      raise Error.new("'#{command.join(" ")}' failed (exit #{status.exit_code})") unless status.success?
    rescue ex : File::NotFoundError | IO::Error
      raise Error.new("cannot run #{command[0]}: #{ex.message}")
    end

    private def self.setup_steps : Array(Step)
      rule = File.tempname("peerinput", ".rules")
      modules = File.tempname("peerinput", ".conf")
      File.write(rule, RULE)
      File.write(modules, "uinput\n")
      at_exit { File.delete?(rule); File.delete?(modules) }
      [
        Step.new("udev rule giving #{GROUP} access to #{UINPUT}", [
          ["install", "-m", "644", rule, UDEV_RULE],
          ["install", "-m", "644", modules, MODULES],
          ["modprobe", "uinput"],
          ["udevadm", "control", "--reload"],
          ["udevadm", "trigger", "--action=add", "--sysname-match=uinput"],
        ], root: true) { File.read(UDEV_RULE) == RULE && File.exists?(MODULES) rescue false },
        Step.new("add #{user} to the #{GROUP} group", [["usermod", "-aG", GROUP, user]], root: true) { member? },
      ]
    end

    private def self.unit_step : Step
      Step.new("systemd user service #{UNIT}", [
        ["systemctl", "--user", "daemon-reload"],
        ["systemctl", "--user", "enable", UNIT],
        ["systemctl", "--user", "restart", UNIT],
      ], before: -> { write_unit }) { File.read(Paths.unit_file) == unit_content && unit_state == "active" rescue false }
    end

    private def self.apply(steps : Array(Step)) : Nil
      done, pending = steps.partition(&.done?)
      done.each { |step| puts "ok        #{step.label}" }
      root = pending.select(&.root?)
      confirmed = root.empty? || confirm_root(root)
      pending.each do |step|
        if step.root? && !confirmed
          puts "skipped   #{step.label}"
          next
        end
        step.apply
        puts "done      #{step.label}"
      end
    end

    private def self.confirm_root(steps : Array(Step)) : Bool
      raise Error.new("root steps need a terminal; run peerinput enable in one") unless STDIN.tty?
      puts "These steps need root:"
      steps.each { |step| step.lines.each { |line| puts "  #{line}" } }
      print "Run them with sudo? [y/N] "
      STDOUT.flush
      STDIN.gets.try(&.strip.downcase).in?("y", "yes")
    end

    private def self.write_unit : Nil
      Dir.mkdir_p(Paths.unit_file.parent)
      File.write(Paths.unit_file, unit_content, perm: 0o644)
    end

    private def self.unit_content : String
      <<-UNIT
        [Unit]
        Description=peerinput: share this machine's keyboard and touchpad with sshbridge peers

        [Service]
        Type=simple
        ExecStart=#{Process.executable_path || "/usr/local/bin/peerinput"} daemon
        Restart=on-failure
        RestartSec=5

        [Install]
        WantedBy=default.target

        UNIT
    end

    private def self.unit_state : String
      output = IO::Memory.new
      Process.run("systemctl", ["--user", "is-active", UNIT], output: output)
      output.to_s.strip.presence || "unknown"
    rescue File::Error | IO::Error
      "unknown"
    end

    private def self.log_excerpt : String
      output = IO::Memory.new
      Process.run("journalctl", ["--user", "-u", UNIT, "-n", "5", "-o", "cat", "--no-pager"], output: output)
      lines = output.to_s.lines.reject(&.blank?)
      return "" if lines.empty?
      "\nLast log lines:\n#{lines.map { |line| "  #{line}" }.join("\n")}\nFull log: peerinput logs"
    rescue File::Error | IO::Error
      ""
    end

    private def self.user : String
      ENV["USER"]? || `id -un`.strip
    end

    # Whether the user is listed in the group database (applies at next login).
    private def self.member? : Bool
      `id -nG #{user}`.split.includes?(GROUP)
    end

    # Groups of the running process.
    private def self.groups : Array(String)
      `id -nG`.split
    end
  end
end
