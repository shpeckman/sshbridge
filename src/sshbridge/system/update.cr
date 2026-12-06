module SSHBridge
  # :nodoc:
  #
  # Updates the installed binary from the git checkout it was built from.
  module Update
    extend self

    # Checkout this binary was compiled from.
    SOURCE = Path[{{ __DIR__ }}, "..", "..", ".."].normalize

    # Returns the version installed afterwards.
    def run : String
      unless Dir.exists?(SOURCE / ".git")
        raise Error.new("source checkout #{SOURCE} not found; clone sshbridge there again and run: make install")
      end
      Service.execute(["git", "-C", SOURCE.to_s, "pull", "--ff-only"], false)
      latest = shard_version
      if latest == VERSION
        puts "sshbridge #{VERSION} is up to date"
        return VERSION
      end
      Askpass.prepare || raise Error.new("installing needs sudo: run this in a terminal or install ksshaskpass")
      Service.execute(["make", "-C", SOURCE.to_s, "install", "clean"], false)
      Service.restart if File.exists?(Paths.user_unit)
      puts "Updated sshbridge #{VERSION} -> #{latest}"
      latest
    end

    # Updates each paired peer that does not run *version*. With a terminal
    # sudo asks on the peer; without one the password comes from a dialog
    # here. Returns false when a peer could not be updated.
    def peers(version : String, force : Bool) : Bool
      PeerStore.load.peers.keys.reduce(true) do |ok, peer|
        update_peer(peer, version, force) && ok
      rescue ex : Error
        STDERR.puts "sshbridge: #{peer}: #{ex.message}"
        false
      end
    end

    private def update_peer(peer : String, version : String, force : Bool) : Bool
      unless running = peer_version(peer)
        puts "#{peer}: not reached; update it later with: ssh -t #{peer} sshbridge update"
        return true
      end
      return true.tap { puts "#{peer}: sshbridge #{running} is up to date" } if running == version
      puts "Updating #{peer} (sshbridge #{running})"
      flags = force ? ["-f"] : [] of String
      if STDIN.tty? && STDOUT.tty?
        status = remote(peer, ["__update"] + flags, nil)
        status = remote(peer, ["update"] + flags, nil) if status == 2
      else
        password = Askpass.ask("sshbridge: password on #{peer} (sudo)")
        raise Error.new("updating needs sudo: run this in a terminal or install ksshaskpass") unless password
        status = remote(peer, ["__update"] + flags, "#{password}\n")
        raise Error.new("sshbridge #{running} cannot update without a terminal; run: ssh -t #{peer} sshbridge update") if status == 2
      end
      raise Error.new("update failed (exit #{status})") unless status == 0
      true
    end

    private def peer_version(peer : String) : String?
      output = IO::Memory.new
      args = SSH.args("-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "--", peer, "sshbridge version")
      status = Process.run("ssh", args, output: output, error: :close)
      output.to_s.strip if status.success?
    end

    # Runs `sshbridge ARGS` on *peer*, on a terminal when *password* is nil,
    # otherwise feeding it on stdin; returns the exit status.
    private def remote(peer : String, args : Array(String), password : String?) : Int32
      command = SSH.command(["sshbridge"] + args)
      if password
        Process.run("ssh", SSH.args("-T", "--", peer, command), input: IO::Memory.new(password),
          output: :inherit, error: :inherit).exit_code
      else
        Process.run("ssh", SSH.args("-t", "--", peer, command), input: :inherit, output: :inherit, error: :inherit).exit_code
      end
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
