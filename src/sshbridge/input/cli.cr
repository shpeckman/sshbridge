require "option_parser"

module SSHBridge::Input
  # :nodoc:
  #
  # Command-line entry point.
  module CLI
    COMMANDS = {
      "enable"  => {"peerinput enable", "Set up device access (sudo, asks first) and start the user service."},
      "disable" => {"peerinput disable", "Stop and remove the user service and the udev rule."},
      "status"  => {"peerinput status [--json]", "Show where input goes, captured devices and peer connections."},
      "switch"  => {"peerinput switch [PEER|local]", "Send input to the next machine in the cycle, or to PEER or back to this machine."},
      "restart" => {"peerinput restart", "Restart the daemon, e.g. after editing the config."},
      "logs"    => {"peerinput logs [-n LINES] [-f]", "Show the daemon's log."},
      "config"  => {"peerinput config [path|check]", "Show the effective config, its file or validate it."},
      "help"    => {"peerinput help [COMMAND]", "Show help."},
    }
    INTERNAL = {"daemon", "sink"}

    def self.run(argv : Array(String)) : Nil
      command = argv.first? || "help"
      args = argv[1..]? || [] of String
      if args.includes?("--help") || args.includes?("-h")
        help([command])
      else
        dispatch(command, args)
      end
    rescue ex : Error
      STDERR.puts "peerinput: #{ex.message}"
      exit 1
    rescue ex : Usage
      STDERR.puts "peerinput: #{ex.message}"
      STDERR.puts "usage: #{COMMANDS[ex.command]?.try(&.[0]) || "peerinput COMMAND"}"
      exit 2
    end

    private class Usage < Exception
      getter command : String

      def initialize(@command : String, message : String)
        super(message)
      end
    end

    private def self.dispatch(command : String, args : Array(String)) : Nil
      case command
      when "enable"               then none(command, args) && Service.enable
      when "disable"              then none(command, args) && Service.disable
      when "restart"              then none(command, args) && Service.restart
      when "status"               then status(args)
      when "switch"               then switch(args)
      when "logs"                 then logs(args)
      when "config"               then config(args)
      when "help", "--help", "-h" then help(args)
      when "daemon"               then none(command, args) && daemon
      when "sink"                 then Sink.run
      else
        hint = suggest(command)
        raise Usage.new(command, "unknown command '#{command}'#{hint}")
      end
    end

    private def self.none(command : String, args : Array(String)) : Bool
      raise Usage.new(command, "unexpected argument '#{args.first}'") unless args.empty?
      true
    end

    private def self.daemon : Nil
      Daemon.new(Config.load).run
    end

    private def self.status(args : Array(String)) : Nil
      json = false
      args.each do |arg|
        arg == "--json" ? (json = true) : raise Usage.new("status", "unknown option '#{arg}'")
      end
      reply = request({"cmd" => "status"})
      if json
        puts reply.to_json
        return
      end
      pending = reply["pending"].as_s?
      puts "input:    #{reply["active"].as_s}#{pending ? " (switching to #{pending})" : ""}"
      puts "hotkey:   #{reply["hotkey"].as_s} cycles #{reply["targets"].as_a.join(" → ")}"
      puts "devices:"
      reply["devices"].as_a.each { |device| puts "  #{device["kind"].as_s.ljust(9)} #{device["name"].as_s} (#{device["path"].as_s})" }
      links = reply["links"].as_a
      puts "links:    #{links.empty? ? "none" : links.map { |link| "#{link["peer"].as_s} (#{link["state"].as_s}, pointer scale #{link["scale"]})" }.join(", ")}"
    end

    private def self.switch(args : Array(String)) : Nil
      raise Usage.new("switch", "expected at most one target") if args.size > 1
      data = {"cmd" => "switch"}
      args.first?.try { |target| data["target"] = target }
      reply = request(data, Link::CONNECT_TIMEOUT + 5.seconds)
      puts "input goes to #{reply["active"].as_s}"
    end

    private def self.logs(args : Array(String)) : Nil
      lines = 50
      follow = false
      parser = OptionParser.new do |opts|
        opts.on("-n LINES", "--lines LINES", "") { |value| lines = value.to_i? || raise Usage.new("logs", "LINES must be a number") }
        opts.on("-f", "--follow", "") { follow = true }
        opts.invalid_option { |option| raise Usage.new("logs", "unknown option '#{option}'") }
        opts.missing_option { |option| raise Usage.new("logs", "#{option} needs a value") }
        opts.unknown_args { |rest| raise Usage.new("logs", "unexpected argument '#{rest.first}'") unless rest.empty? }
      end
      parser.parse(args)
      Service.logs(lines, follow)
    end

    private def self.config(args : Array(String)) : Nil
      case args
      when [] of String
        config = Config.load
        puts "hotkey: #{config.hotkey}"
        puts "targets: [#{config.target_names.join(", ")}]#{config.targets ? "" : " # all sshbridge peers"}"
        puts "devices: [#{config.devices.join(", ")}]#{config.devices.empty? ? " # every keyboard, pointer and touchpad" : ""}"
      when ["path"] then puts Paths.config_file
      when ["check"]
        Config.load
        puts "#{Paths.config_file}: ok"
      else
        raise Usage.new("config", "unexpected argument '#{args.first}'")
      end
    end

    private def self.request(fields : Hash(String, String), timeout : Time::Span = 5.seconds) : JSON::Any
      Control.request(fields, timeout)
    rescue ex : Control::Down
      raise Error.new(Service.daemon_down(ex.message))
    rescue ex : IO::TimeoutError
      raise Error.new("daemon did not answer in #{timeout.total_seconds.to_i} s; see: peerinput logs")
    end

    private def self.help(args : Array(String)) : Nil
      if (command = args.first?) && !command.in?("help", "--help", "-h")
        usage, text = COMMANDS[command]? || raise Usage.new("help", "unknown command '#{command}'#{suggest(command)}")
        puts "usage: #{usage}", "", text
        return
      end
      puts "peerinput — share this machine's keyboard and touchpad with sshbridge peers", ""
      width = COMMANDS.each_value.max_of(&.[0].size)
      COMMANDS.each_value { |usage, text| puts "  #{usage.ljust(width)}  #{text}" }
      puts "", "Press the hotkey (default ctrl+alt+space) to cycle input: local → peers → local."
      puts "Config: #{Paths.config_file}"
    end

    private def self.suggest(command : String) : String
      match = Levenshtein.find(command, COMMANDS.keys, 2)
      match ? ". Did you mean '#{match}'?" : ""
    end
  end
end

require "levenshtein"
