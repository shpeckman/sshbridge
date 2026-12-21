module SSHBridge
  # :nodoc:
  #
  # Updates the installed binary from the GitHub releases, through the
  # installer each release carries (the one users pipe from curl to sh).
  module Update
    extend self

    # Release page of the project.
    RELEASES = "https://github.com/shpeckman/sshbridge/releases"

    # Command that installs the newest release.
    INSTALL_COMMAND = "curl -fsSL #{RELEASES}/latest/download/install.sh | sh"

    # Returns the version installed afterwards.
    def run : String
      latest = latest_release || raise Error.new("cannot look up the newest release at #{RELEASES}")
      unless newer?(latest, VERSION)
        puts "sshbridge #{VERSION} is up to date"
        return VERSION
      end
      Askpass.prepare || raise Error.new("installing needs sudo: run this in a terminal or install ksshaskpass")
      install(latest)
      Service.restart if File.exists?(Paths.user_unit)
      puts "Updated sshbridge #{VERSION} -> #{latest}"
      latest
    end

    # Sudoers file that lets the user's daemon run `__install` without a
    # password, for `auto_update`.
    SUDOERS = Path["/etc/sudoers.d/sshbridge-update"]

    # Installs the newest release when it is newer; runs as root, through the
    # `SUDOERS` rule. Takes no input from the user beyond the binary's path.
    def install_as_root : Nil
      raise Error.new("__install runs as root, through sudo") unless LibC.getuid == 0
      latest = latest_release || raise Error.new("cannot look up the newest release at #{RELEASES}")
      unless newer?(latest, VERSION)
        puts "sshbridge #{VERSION} is up to date"
        return
      end
      install(latest, Path[executable].parent.parent.to_s)
      puts "#{INSTALLED} #{latest}"
    end

    private INSTALLED = "Installed sshbridge"

    # Installs the newest release through the `SUDOERS` rule and restarts the
    # service when it changed; returns why it failed, or nil.
    def unattended : String?
      output = IO::Memory.new
      status = Process.run("sudo", ["-n", executable, "__install"], output: output, error: output)
      text = output.to_s
      unless status.success?
        last = text.lines.map(&.strip).reject(&.empty?).last? || "exit #{status.exit_code}"
        return text.includes?("password is required") ? "#{last}; run: sshbridge enable" : last
      end
      Process.run("systemctl", ["--user", "--no-block", "restart", Service::UNIT]) if text.includes?(INSTALLED)
      nil
    end

    # The `SUDOERS` rule for this user and binary.
    def sudoers_rule : String
      "# Written by sshbridge enable for auto_update; removed by sshbridge disable.\n" \
      "#{Paths.username} ALL=(root) NOPASSWD: #{executable} __install\n"
    end

    # Whether the `SUDOERS` rule for this user and binary is in place.
    def unattended? : Bool
      stamp = Paths.sudoers_stamp
      File.exists?(stamp) && File.read(stamp) == sudoers_rule &&
        Process.run("sudo", ["-k", "-n", "-l", executable, "__install"], output: :close, error: :close).success?
    rescue File::Error | IO::Error
      false
    end

    # Raises unless root owns the binary and its directory and nobody else
    # can write them, as a passwordless sudo rule for it requires.
    def check_root_owned : Nil
      path = Path[executable]
      [path, path.parent].each do |entry|
        info = File.info(entry)
        next if info.owner_id == "0" && !info.permissions.includes?(File::Permissions::GroupWrite) &&
                !info.permissions.includes?(File::Permissions::OtherWrite)
        raise Error.new("auto_update: #{entry} must belong to root and be writable only by root; install sshbridge with install.sh or make install")
      end
    end

    # Path of the running binary.
    def executable : String
      Process.executable_path || raise Error.new("cannot locate the sshbridge binary")
    end

    # Runs release *version*'s installer, which asks sudo for the password
    # unless it runs as root; *prefix* overrides its install prefix.
    private def install(version : String, prefix : String? = nil) : Nil
      script = File.tempfile("sshbridge-install", ".sh", &.close)
      url = "#{RELEASES}/download/v#{version}/install.sh"
      raise Error.new("cannot download #{url}") unless curl(["-o", script.path, url])
      env = {"SSHBRIDGE_VERSION" => version, "SSHBRIDGE_UPDATE" => "1"}
      prefix.try { |dir| env["PREFIX"] = dir }
      status = Process.run("sh", [script.path], env: env,
        input: :inherit, output: :inherit, error: :inherit)
      raise Error.new("installing sshbridge #{version} failed (exit #{status.exit_code})") unless status.success?
    ensure
      script.try &.delete
    end

    # Installer for the Claude Code plugin and pi extension, which the release
    # installer and `make install` put in PREFIX/share/sshbridge.
    private def installer : Path
      Path[executable].parent.parent / "share" / "sshbridge" / "plugin" / "install.sh"
    end

    # Exit status of the installer when neither agent is installed.
    NO_AGENT = 3

    # Installs or updates the agent plugins here; returns what it did
    # ("updated (Claude Code, pi)").
    def plugins : String
      path = installer
      raise Error.new("#{path} not found; reinstall sshbridge: #{INSTALL_COMMAND}") unless File.exists?(path)
      output = IO::Memory.new
      status = Process.run(path.to_s, output: output, error: output)
      lines = output.to_s.lines.map(&.strip).reject(&.empty?)
      return "skipped: neither Claude Code nor pi is installed" if status.exit_code == NO_AGENT
      raise Error.new("plugins failed: #{lines.last? || "exit #{status.exit_code}"}") unless status.success?
      agents = {"Claude Code", "pi"}.select { |agent| lines.any?(&.starts_with?("#{agent}:")) }
      "updated (#{agents.join(", ")})"
    end

    # True for a release version such as "0.1.12".
    def release?(version : String) : Bool
      version.matches?(/\A\d{1,4}\.\d{1,4}\.\d{1,4}\z/)
    end

    # Version in the URL of a release page such as ".../releases/tag/v0.1.12".
    def release_tag(url : String) : String?
      version = url.match(/\/releases\/tag\/v([^\/\s]+)\z/).try(&.[1]) || return
      version if release?(version)
    end

    # Newest release on GitHub whose files download, nil when GitHub is
    # unreachable or the release is still being uploaded.
    def latest_release : String?
      output = IO::Memory.new
      return unless curl(["-o", "/dev/null", "-w", "%{url_effective}", "#{RELEASES}/latest"], output)
      release_tag(output.to_s).try { |version| version if ready?(version) }
    end

    # Files of release *version* the installer downloads.
    def assets(version : String) : Array(String)
      ["install.sh", "SHA256SUMS", "sshbridge-#{version}-linux-x86_64.tar.gz"]
    end

    # Whether every file in `#assets` downloads: CI uploads them after the
    # release appears, and GitHub serves them a little later still.
    private def ready?(version : String) : Bool
      assets(version).all? { |name| curl(["-o", "/dev/null", "-r", "0-0", "#{RELEASES}/download/v#{version}/#{name}"]) }
    end

    # Stores the newest release; keeps the last record when GitHub is
    # unreachable.
    def record_latest : Nil
      latest = latest_release || return
      Files.write(Paths.latest_release, "#{latest}\n", 0o644)
    rescue ex : IO::Error | File::Error
      Log.warn { "release check failed: #{ex.message}" }
    end

    # Release newer than this binary from the daemon's last check, if any.
    def available : String?
      latest = File.read(Paths.latest_release).strip
      latest if release?(latest) && newer?(latest, VERSION)
    rescue File::NotFoundError | IO::Error
      nil
    end

    # True when release *a* is newer than *b*.
    def newer?(a : String, b : String) : Bool
      SemanticVersion.parse(a) > SemanticVersion.parse(b)
    rescue ArgumentError
      false
    end

    private def curl(args : Array(String), output : IO? = nil) : Bool
      Process.run("curl", ["-fsSL", "--max-time", "60"] + args,
        output: output || Process::Redirect::Close, error: Process::Redirect::Close).success?
    rescue File::NotFoundError | IO::Error
      false
    end
  end
end
