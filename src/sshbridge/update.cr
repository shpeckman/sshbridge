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
      Service.execute(["make", "-C", SOURCE.to_s, "install", "clean"], false)
      Service.restart if File.exists?(Paths.user_unit)
      puts "Updated sshbridge #{VERSION} -> #{latest}"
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
