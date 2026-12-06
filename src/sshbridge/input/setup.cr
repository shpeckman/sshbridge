module SSHBridge::Input
  # :nodoc:
  #
  # Root setup for input sharing: a udev rule giving the `input` group
  # /dev/uinput, the uinput module at boot and the user's membership in that
  # group, which also grants reading the input devices.
  module Setup
    extend self

    GROUP     = "input"
    UINPUT    = "/dev/uinput"
    UDEV_RULE = "/etc/udev/rules.d/70-sshbridge-input.rules"
    MODULES   = "/etc/modules-load.d/sshbridge-input.conf"
    RULE      = %(KERNEL=="uinput", SUBSYSTEM=="misc", MODE="0660", GROUP="#{GROUP}", OPTIONS+="static_node=uinput"\n)
    MODULE    = "uinput\n"
    # Other input sharing tools that grab the same devices.
    CONFLICTS = %w(deskflow deskflow-core deskflow-server barrier barriers input-leap input-leaps synergy synergys)

    def steps : Array(Service::Step)
      user = Paths.username
      rule = File.tempname("sshbridge-input", ".rules")
      modules = File.tempname("sshbridge-input", ".conf")
      [
        Service::Step.new("udev rule giving #{GROUP} access to #{UINPUT}", [
          ["install", "-m", "644", rule, UDEV_RULE],
          ["install", "-m", "644", modules, MODULES],
          ["modprobe", "uinput"],
          ["udevadm", "control", "--reload"],
          ["udevadm", "trigger", "--action=add", "--sysname-match=uinput"],
        ], root: true,
          before: -> { File.write(rule, RULE); File.write(modules, MODULE) },
          after: -> { File.delete?(rule); File.delete?(modules); nil },
        ) { installed? },
        Service::Step.new("add #{user} to the #{GROUP} group", [["usermod", "-aG", GROUP, user]], root: true) { member? },
      ]
    end

    # The step removing the rule and module file, or nil when neither exists.
    def remove_step : Service::Step?
      return unless File.exists?(UDEV_RULE) || File.exists?(MODULES)
      Service::Step.new("remove #{UDEV_RULE} and #{MODULES}", [["rm", "-f", UDEV_RULE, MODULES]], root: true) do
        !File.exists?(UDEV_RULE) && !File.exists?(MODULES)
      end
    end

    def installed? : Bool
      File.exists?(UDEV_RULE) && File.read(UDEV_RULE) == RULE && File.exists?(MODULES)
    rescue File::Error
      false
    end

    # Whether the user is listed in the group, which applies to new logins.
    def member? : Bool
      groups(Paths.username).includes?(GROUP)
    end

    # Whether this process already holds the group's access.
    def active? : Bool
      File::Info.writable?(UINPUT)
    end

    # The running input sharing tool that competes for the devices, if any.
    def conflict : String?
      CONFLICTS.find { |name| Process.run("pgrep", ["-x", name], output: :close, error: :close).success? rescue false }
    end

    private def groups(user : String) : Array(String)
      output = IO::Memory.new
      Process.run("id", ["-nG", user], output: output, error: :close)
      output.to_s.split
    rescue File::NotFoundError | IO::Error
      [] of String
    end
  end
end
