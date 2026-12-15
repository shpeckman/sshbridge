require "yaml"
require "system"

module SSHBridge
  # :nodoc:
  struct Config
    include YAML::Serializable

    getter name : String = Config.hostname
    getter discovery_port : Int32 = 24801
    getter pair_port : Int32 = 24802
    getter announce_interval : Int32 = 5
    getter ssh_port : Int32 = 22
    getter inbox : String = "Downloads"
    getter forwards : Array(Forward) = [] of Forward
    getter clipboard : Bool = true
    getter notifications : Bool = true
    getter max_jobs : Int32 = 2
    getter auto_update : Bool = false
    getter input : Input::Config? = nil
    getter peer : String? = nil

    def self.load : Config
      path = Paths.config_file
      from_yaml(File.exists?(path) ? File.read(path).presence || "{}" : "{}")
    rescue ex : YAML::ParseException
      raise Error.new("#{Paths.config_file}: #{ex.message}")
    end

    def self.hostname : String
      System.hostname.split('.').first.downcase
    end

    def after_initialize
      raise Error.new("config: invalid name #{name.inspect} (use a-z, 0-9 and -)") unless Valid.name?(name)
      {discovery_port, pair_port, ssh_port}.each do |port|
        raise Error.new("config: invalid port #{port}") unless Valid.port?(port)
      end
      raise Error.new("config: announce_interval must be positive") unless announce_interval > 0
      raise Error.new("config: max_jobs must be positive") unless max_jobs > 0
      peer.try { |name| raise Error.new("config: invalid peer #{name.inspect}") unless Valid.name?(name) }
    end

    def forwards(peer : String) : Array(Forward)
      forwards.select(&.peer.==(peer))
    end

    # A peer counts as online while its beacons arrive within this window.
    def online_window : Time::Span
      (announce_interval * 3).seconds
    end
  end
end
