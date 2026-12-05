require "yaml"

module PeerInput
  # :nodoc:
  #
  # Settings from ~/.config/peerinput/config.yml; every key is optional.
  struct Config
    include YAML::Serializable

    getter hotkey : String = "ctrl+alt+space"
    getter targets : Array(String)? = nil
    getter devices : Array(String) = [] of String

    def initialize
    end

    def self.load : Config
      path = Paths.config_file
      return new unless File.exists?(path)
      text = File.read(path)
      config = text.blank? ? new : from_yaml(text)
      config.validate(path)
      config
    rescue ex : YAML::ParseException
      raise Error.new("#{path}: #{ex.message}")
    end

    # The peers the hotkey cycles through after this machine.
    def target_names : Array(String)
      @targets || Peers.names
    end

    protected def validate(path : Path) : Nil
      Hotkey.parse(@hotkey)
      if (targets = @targets) && targets.includes?(Daemon::LOCAL)
        raise Error.new("#{path}: targets: '#{Daemon::LOCAL}' is implied; list peers only")
      end
    rescue ex : Error
      raise ex if ex.message.try(&.starts_with?(path.to_s))
      raise Error.new("#{path}: #{ex.message}")
    end
  end
end
