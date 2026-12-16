require "system/user"

module SSHBridge
  # :nodoc:
  #
  # Every file location the bridge reads or writes, resolved from the
  # environment on each call so specs can redirect HOME and XDG dirs.
  module Paths
    extend self

    def ssh_dir : Path
      Path.home / ".ssh"
    end

    def identity : Path
      ssh_dir / "sshbridge_ed25519"
    end

    def user_ssh_config : Path
      ssh_dir / "config"
    end

    def authorized_keys : Path
      ssh_dir / "authorized_keys"
    end

    def config_home : Path
      Path[ENV["XDG_CONFIG_HOME"]?.presence || (Path.home / ".config").to_s]
    end

    def config_dir : Path
      config_home / "sshbridge"
    end

    def user_unit : Path
      config_home / "systemd" / "user" / "sshbridge.service"
    end

    # Records which firewall backend `sshbridge enable` opened ports on.
    def firewall_stamp : Path
      config_dir / "firewall"
    end

    # The sudoers rule `enable` installed for `auto_update`.
    def sudoers_stamp : Path
      config_dir / "sudoers"
    end

    def config_file : Path
      config_dir / "config.yml"
    end

    def peers_file : Path
      config_dir / "peers.json"
    end

    def ssh_config : Path
      config_dir / "ssh_config"
    end

    def known_hosts : Path
      config_dir / "known_hosts"
    end

    def runtime_dir : Path
      if base = ENV["XDG_RUNTIME_DIR"]?.presence
        Path[base, "sshbridge"]
      else
        Path["/tmp", "sshbridge-#{LibC.getuid}"]
      end
    end

    def state_dir : Path
      base = ENV["XDG_STATE_HOME"]?.presence || (Path.home / ".local" / "state").to_s
      Path[base, "sshbridge"]
    end

    # Newest release the daemon found on GitHub.
    def latest_release : Path
      state_dir / "latest"
    end

    def jobs_file : Path
      state_dir / "jobs.json"
    end

    def job_logs : Path
      state_dir / "jobs"
    end

    def job_log(id : Int32) : Path
      job_logs / "#{id}.log"
    end

    # Directories shared with peers, written by `sshbridge share`.
    def shares_file : Path
      config_dir / "shares.json"
    end

    # Each file's state on both sides after the last sync of share *name* with *peer*.
    def share_base(name : String, peer : String) : Path
      share_state(name) / "#{peer}.json"
    end

    def share_state(name : String) : Path
      state_dir / "shares" / name
    end

    def control_socket : Path
      runtime_dir / "control.sock"
    end

    def master_socket(peer : String) : Path
      runtime_dir / "#{peer}.sock"
    end

    # The socket of *peer*'s transfer connection (`SSH.rsh`).
    def bulk_socket(peer : String) : Path
      runtime_dir / "#{peer}.bulk"
    end

    def username : String
      System::User.find_by(id: LibC.getuid.to_s).username
    end
  end

  # :nodoc:
  module Files
    extend self

    # Replaces *path* atomically with *content*, creating its directory.
    # The content reaches the disk before the rename, so a crash leaves the
    # old or the new file, never an empty one.
    def write(path : Path, content : String, mode : Int32 = 0o600) : Nil
      Dir.mkdir_p(path.parent, 0o700)
      temp = Path["#{path}.tmp"]
      File.open(temp, "w", perm: mode) do |file|
        file.print(content)
        file.fsync
      end
      File.chmod(temp, mode)
      File.rename(temp, path)
    end

    def lines(path : Path) : Array(String)
      File.exists?(path) ? File.read_lines(path) : [] of String
    end

    def write_lines(path : Path, lines : Array(String)) : Nil
      write(path, lines.join { |line| "#{line}\n" })
    end
  end
end
