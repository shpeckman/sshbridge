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
    @[YAML::Field(converter: SSHBridge::Input::Config::Factors)]
    getter scale : Hash(String, Float64) = {} of String => Float64
    # Peer → side of this desktop the peer sits beyond.
    getter edges : Hash(String, Edge::Side) = {} of String => Edge::Side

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

    def after_initialize
      Hotkey.parse(@hotkey)
      if (targets = @targets) && targets.includes?(Router::LOCAL)
        raise Error.new("targets: '#{Router::LOCAL}' is implied; list peers only")
      end
      @scale.each do |peer, factor|
        raise Error.new("scale: #{peer}: must be greater than 0") unless factor > 0
      end
      @edges.group_by(&.[1]).each do |side, pairs|
        next if pairs.size == 1
        raise Error.new("edges: #{pairs.join(" and ", &.[0])} are both #{side.to_s.downcase}")
      end
    rescue ex : Error
      raise Error.new("config: input: #{ex.message}")
    end
  end
end
