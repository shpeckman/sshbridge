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

    # Runs release *version*'s installer, which asks sudo for the password.
    private def install(version : String) : Nil
      script = File.tempfile("sshbridge-install", ".sh", &.close)
      url = "#{RELEASES}/download/v#{version}/install.sh"
      raise Error.new("cannot download #{url}") unless curl(["-o", script.path, url])
      status = Process.run("sh", [script.path], env: {"SSHBRIDGE_VERSION" => version, "SSHBRIDGE_UPDATE" => "1"},
        input: :inherit, output: :inherit, error: :inherit)
      raise Error.new("installing sshbridge #{version} failed (exit #{status.exit_code})") unless status.success?
    ensure
      script.try &.delete
    end

    # Installer for the Claude Code and Kimi Code plugins, which the release
    # installer and `make install` put in PREFIX/share/sshbridge.
    private def installer : Path
      binary = Process.executable_path || raise Error.new("cannot locate the sshbridge binary")
      Path[binary].parent.parent / "share" / "sshbridge" / "plugin" / "install.sh"
    end

    # Exit status of the installer when neither agent is installed.
    NO_AGENT = 3

    # Installs or updates the agent plugins here; returns what it did
    # ("updated (Claude Code, Kimi Code)").
    def plugins : String
      path = installer
      raise Error.new("#{path} not found; reinstall sshbridge: #{INSTALL_COMMAND}") unless File.exists?(path)
      output = IO::Memory.new
      status = Process.run(path.to_s, output: output, error: output)
      lines = output.to_s.lines.map(&.strip).reject(&.empty?)
      return "skipped: neither Claude Code nor Kimi Code is installed" if status.exit_code == NO_AGENT
      raise Error.new("plugins failed: #{lines.last? || "exit #{status.exit_code}"}") unless status.success?
      agents = {"Claude Code", "Kimi Code"}.select { |agent| lines.any?(&.starts_with?("#{agent}:")) }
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

    # Newest release on GitHub, nil when GitHub is unreachable.
    def latest_release : String?
      output = IO::Memory.new
      release_tag(output.to_s) if curl(["-o", "/dev/null", "-w", "%{url_effective}", "#{RELEASES}/latest"], output)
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
