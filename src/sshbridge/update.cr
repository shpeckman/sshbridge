module SSHBridge
  # :nodoc:
  #
  # Updates the installed binary from the git checkout it was built from.
  module Update
    extend self

    # Checkout this binary was compiled from.
    SOURCE = Path[{{ __DIR__ }}, "..", ".."].normalize

    def run : Nil
      unless Dir.exists?(SOURCE / ".git")
        raise Error.new("source checkout #{SOURCE} not found; clone sshbridge there again and run: make install")
      end
      Service.execute(["git", "-C", SOURCE.to_s, "pull", "--ff-only"], false)
      latest = shard_version
      if latest == VERSION
        puts "sshbridge #{VERSION} is up to date"
        return
      end
      Askpass.prepare || raise Error.new("installing needs sudo: run this in a terminal or install ksshaskpass")
      Service.execute(["make", "-C", SOURCE.to_s, "install", "clean"], false)
      Service.restart if File.exists?(Paths.user_unit)
      puts "Updated sshbridge #{VERSION} -> #{latest}"
    end

    # True for a release version such as "0.1.12".
    def release?(version : String) : Bool
      version.matches?(/\A\d{1,4}\.\d{1,4}\.\d{1,4}\z/)
    end

    # Newest `vX.Y.Z` tag in `git ls-remote --tags` *output*.
    def newest_tag(output : String) : String?
      output.lines
        .compact_map { |line| line.match(/\trefs\/tags\/v(\S+)\z/).try(&.[1]) }
        .select { |version| release?(version) }
        .max_by? { |version| SemanticVersion.parse(version) }
    end

    # Stores the newest release on the checkout's remote; keeps the last
    # record when the checkout or the network is unavailable.
    def record_latest : Nil
      return unless Dir.exists?(SOURCE / ".git")
      output = IO::Memory.new
      status = Process.run("git", ["-C", SOURCE.to_s, "ls-remote", "--tags", "--refs", "origin"],
        env: {"GIT_TERMINAL_PROMPT" => "0", "GIT_SSH_COMMAND" => "ssh -o BatchMode=yes"},
        output: output, error: Process::Redirect::Close)
      return unless status.success?
      latest = newest_tag(output.to_s) || return
      Files.write(Paths.latest_release, "#{latest}\n", 0o644)
    rescue ex : IO::Error | File::NotFoundError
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

    private def shard_version : String
      output = IO::Memory.new
      status = Process.run("shards", ["version", SOURCE.to_s], output: output)
      raise Error.new("cannot read the version in #{SOURCE}") unless status.success?
      output.to_s.strip
    rescue ex : File::NotFoundError | IO::Error
      raise Error.new("cannot run shards: #{ex.message}")
    end
  end
end
