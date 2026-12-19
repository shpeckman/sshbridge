require "yaml"

module SSHBridge::Input
  # :nodoc:
  #
  # The `input:` section of ~/.config/sshbridge/config.yml; every key is
  # optional and its presence turns input sharing on.
  struct Config
    include YAML::Serializable

    getter hotkey : String = "ctrl+alt+space"
    getter targets : Array(String)? = nil
    getter devices : Array(String) = [] of String
    # Devices that stay with this machine wherever input goes. poltergeist's
    # are the virtual keyboard and mouse a program drives this desktop with.
    getter ignore : Array(String) = ["poltergeist"]
    @[YAML::Field(converter: SSHBridge::Input::Config::Factors)]
    getter scale : Hash(String, Float64) = {} of String => Float64

    # :nodoc:
    # Reads a mapping of peer names to numbers, integers included.
    module Factors
      def self.from_yaml(ctx : YAML::ParseContext, node : YAML::Nodes::Node) : Hash(String, Float64)
        Hash(String, Float64 | Int64).new(ctx, node).transform_values(&.to_f)
      end

      def self.to_yaml(value : Hash(String, Float64), yaml : YAML::Nodes::Builder) : Nil
        value.to_yaml(yaml)
      end
    end

    def initialize
    end

    # Whether a device called *name* is shared: none of `#ignore` is in its
    # name, and one of `#devices` is, unless that is empty.
    def shares?(name : String) : Bool
      name = name.downcase
      return false if @ignore.any? { |part| name.includes?(part.downcase) }
      @devices.empty? || @devices.any? { |part| name.includes?(part.downcase) }
    end

    def after_initialize
      Hotkey.parse(@hotkey)
      if (targets = @targets) && targets.includes?(Router::LOCAL)
        raise Error.new("targets: '#{Router::LOCAL}' is implied; list peers only")
      end
      @scale.each do |peer, factor|
        raise Error.new("scale: #{peer}: must be greater than 0") unless factor > 0
      end
    rescue ex : Error
      raise Error.new("config: input: #{ex.message}")
    end
  end
end
