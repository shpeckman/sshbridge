module PeerInput
  # :nodoc:
  #
  # File locations, following the XDG base directories.
  module Paths
    extend self

    def config_home : Path
      Path[ENV["XDG_CONFIG_HOME"]? || Path.home.join(".config").to_s]
    end

    def config_file : Path
      config_home / "peerinput" / "config.yml"
    end

    def peers_file : Path
      config_home / "sshbridge" / "peers.json"
    end

    def ssh_config : Path
      config_home / "sshbridge" / "ssh_config"
    end

    def unit_file : Path
      config_home / "systemd" / "user" / Service::UNIT
    end

    def runtime_dir : Path
      if dir = ENV["XDG_RUNTIME_DIR"]?
        Path[dir] / "peerinput"
      else
        Path["/tmp/peerinput-#{LibC.getuid}"]
      end
    end

    def socket : Path
      runtime_dir / "control.sock"
    end
  end
end
