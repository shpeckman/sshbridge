require "yaml"

module SSHBridge::Input
  # :nodoc:
  #
  # Settings from ~/.config/peerinput/config.yml; every key is optional.
  struct Config
    include YAML::Serializable

    getter hotkey : String = "ctrl+alt+space"
    getter targets : Array(String)? = nil
    getter devices : Array(String) = [] of String
    @[YAML::Field(converter: Input::Config::Factors)]
    getter scale : Hash(String, Float64) = {} of String => Float64

    # :nodoc:
    # Reads a mapping of peer names to numbers, integers included.
    module Factors
      def self.from_yaml(ctx : YAML::ParseContext, node : YAML::Nodes::Node) : Hash(String, Float64)
        Hash(String, Float64 | Int64).new(ctx, node).transform_values(&.to_f)
      end
    end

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
      @scale.each do |peer, factor|
        raise Error.new("#{path}: scale: #{peer}: must be greater than 0") unless factor > 0
      end
    rescue ex : Error
      raise ex if ex.message.try(&.starts_with?(path.to_s))
      raise Error.new("#{path}: #{ex.message}")
    end
  end
end
