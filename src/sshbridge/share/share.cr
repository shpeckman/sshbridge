require "json"
require "digest/sha256"
require "file_utils"

module SSHBridge
  # :nodoc:
  #
  # A directory shared with peers. The name identifies the share on every
  # machine; each machine keeps its own copy at its own *path*.
  struct Share
    include JSON::Serializable

    NAME = /\A[a-z0-9][a-z0-9._-]{0,62}\z/

    getter name : String
    getter path : String
    getter peers : Array(String)
    # Whether local changes sync as they happen; otherwise only `share sync` does.
    getter? live : Bool = true

    def initialize(@name, @path, @peers, @live = true)
    end

    def root : Path
      Path[@path]
    end

    def with_peers(peers : Array(String)) : Share
      Share.new(@name, @path, peers, @live)
    end
  end

  # :nodoc:
  #
  # The shares of this machine, in `Paths.shares_file`.
  class ShareStore
    getter shares : Hash(String, Share)

    def initialize(@shares = {} of String => Share)
    end

    def self.load : ShareStore
      path = Paths.shares_file
      return new unless File.exists?(path)
      new(Hash(String, Share).from_json(File.read(path)))
    rescue ex : JSON::Error
      raise Error.new("#{Paths.shares_file}: #{ex.message}")
    end

    def save : Nil
      Files.write(Paths.shares_file, @shares.to_pretty_json)
    end

    def []?(name : String) : Share?
      @shares[name]?
    end

    def []=(name : String, share : Share) : Share
      @shares[name] = share
    end

    def delete(name : String) : Share?
      @shares.delete(name)
    end

    def fetch(name : String) : Share
      @shares[name]? || raise Error.new("no share '#{name}'.#{Format.suggest(name, @shares.keys)}".rchop('.'))
    end

    # Returns the share whose directory is *path* or contains it.
    def containing(path : Path) : Share?
      @shares.each_value.find { |share| path == share.root || path.parents.includes?(share.root) }
    end

    # Returns the share other than *name* whose directory contains *root*,
    # lies inside it or is it.
    def overlapping(name : String, root : Path) : Share?
      @shares.each_value.find do |other|
        other.name != name && (root == other.root || root.parents.includes?(other.root) || other.root.parents.includes?(root))
      end
    end

    # Adds *peer* to share *name*, which *peer* offered; a share this machine
    # does not have yet goes in ~/Shared/NAME. Returns the share and whether
    # the store changed.
    def accept(name : String, peer : String) : {Share, Bool}
      if share = @shares[name]?
        return {share, false} if share.peers.includes?(peer)
        return {@shares[name] = share.with_peers(share.peers + [peer]), true}
      end
      raise Error.new("invalid share name '#{name}'") unless Share::NAME.matches?(name)
      root = Path.home / "Shared" / name
      overlapping(name, root).try { |other| raise Error.new("#{root} overlaps share '#{other.name}' (#{other.path})") }
      Dir.mkdir_p(root)
      {@shares[name] = Share.new(name, root.to_s, [peer]), true}
    end

    # Returns share *name*, raising unless it is shared with *peer*.
    def offered(name : String, peer : String) : Share
      share = @shares[name]?
      raise Error.new("share '#{name}' is not shared with #{peer}") unless share && share.peers.includes?(peer)
      share
    end
  end

  # :nodoc:
  #
  # A file's size and modification time in Unix seconds.
  alias FileState = {Int64, Int64}

  # :nodoc:
  #
  # The files and directories of a share's copy that take part in syncing.
  struct Manifest
    include JSON::Serializable

    getter root : String
    getter files : Hash(String, FileState)
    getter dirs : Array(String)

    def initialize(@root, @files, @dirs)
    end
  end

  # :nodoc:
  #
  # Changes to apply to one side's copy before files move: files to move to
  # the trash (when still in the listed state) and conflict renames.
  struct Edits
    include JSON::Serializable

    getter trash : Hash(String, FileState) = {} of String => FileState
    getter renames : Hash(String, String) = {} of String => String

    def initialize
    end

    def empty? : Bool
      @trash.empty? && @renames.empty?
    end
  end

  # :nodoc:
  #
  # Operations on one machine's copy of a share. Both the syncing daemon and
  # the peer's `__share` command call them.
  module ShareTree
    extend self

    TRASH   = ".sshbridge-trash"
    PARTIAL = ".sshbridge-partial"
    STAMP   = "%Y%m%d-%H%M%S"
    KEEP    = 30.days
    # Files the sync never sees: git metadata, sshbridge's own directories and
    # whatever .gitignore or .sshbridgeignore excludes.
    FILTERS = ["--filter=:- .gitignore", "--filter=:- .sshbridgeignore", "--exclude=.git",
               "--exclude=/#{TRASH}/", "--exclude=#{PARTIAL}/"]
    # One `rsync --list-only` line: type, size, UTC time, name.
    LINE = /\A([-dl])\S+\s+([\d,]+)\s+(\d{4})\/(\d\d)\/(\d\d) (\d\d):(\d\d):(\d\d) (.+)\z/

    def stamp : String
      Time.utc.to_s(STAMP)
    end

    # Lists the copy at *root* and drops trash older than 30 days.
    def scan(root : Path) : Manifest
      raise Error.new("#{root} is not a directory") unless Dir.exists?(root)
      prune(root)
      files = {} of String => FileState
      dirs = [] of String
      error = IO::Memory.new
      process = Process.new("rsync", ["-rl", "-8", "--list-only", "--no-human-readable"] + FILTERS + ["--", "#{root}/"],
        env: {"TZ" => "UTC"}, output: :pipe, error: error)
      process.output.each_line { |line| entry(line, files, dirs) }
      status = process.wait
      raise Error.new("cannot list #{root}: #{error.to_s.lines.last? || "rsync exited #{status.exit_code}"}") unless status.success?
      Manifest.new(root.to_s, files, dirs)
    end

    # Returns the SHA-256 of each of *paths* under *root* that exists; a
    # symlink hashes its target.
    def digest(root : Path, paths : Enumerable(String)) : Hash(String, String)
      paths.each_with_object({} of String => String) do |relative, digests|
        path = root / relative
        next unless info = File.info?(path, follow_symlinks: false)
        digests[relative] = info.symlink? ? Digest::SHA256.hexdigest(File.readlink(path)) : Digest::SHA256.new.file(path).hexfinal
      end
    end

    # Renames conflicting files, then moves deleted ones to the trash unless
    # they changed since the scan.
    def apply(root : Path, edits : Edits) : Nil
      edits.renames.each do |from, to|
        source = inside(root, from)
        File.rename(source, inside(root, to)) if File.info?(source, follow_symlinks: false)
      end
      return if edits.trash.empty?
      bin = root / TRASH / stamp
      edits.trash.each do |relative, state|
        source = inside(root, relative)
        next unless state?(source) == state
        target = bin / relative
        Dir.mkdir_p(target.parent)
        File.rename(source, target)
        tidy(root, source.parent)
      end
    end

    # Returns the name a conflicting copy of *relative* gets: the machine that
    # held it and when, before the extension.
    def conflict_name(relative : String, machine : String, at : String) : String
      path = Path.posix(relative)
      extension = path.extension
      name = "#{path.basename(extension)}.conflict-#{machine}-#{at}#{extension}"
      (dir = path.dirname) == "." ? name : "#{dir}/#{name}"
    end

    def state?(path : Path) : FileState?
      File.info?(path, follow_symlinks: false).try { |info| {info.size.to_i64, info.modification_time.to_unix} }
    end

    private def entry(line : String, files : Hash(String, FileState), dirs : Array(String)) : Nil
      return unless match = LINE.match(line.chomp)
      name = match[9]
      return if name.includes?("\\#")
      case match[1]
      when "d"
        dirs << name unless name == "."
      else
        name = name.split(" -> ", 2).first if match[1] == "l"
        time = Time.utc(match[3].to_i, match[4].to_i, match[5].to_i, match[6].to_i, match[7].to_i, match[8].to_i)
        files[name] = {match[2].delete(',').to_i64, time.to_unix}
      end
    end

    # Resolves a path a peer sent, refusing anything outside *root*.
    private def inside(root : Path, relative : String) : Path
      path = Path.posix(relative)
      raise Error.new("share: invalid path '#{relative}'") if path.absolute? || path.parts.any? { |part| part == ".." }
      root.join(path)
    end

    # Removes now-empty directories from *dir* up to *root*.
    private def tidy(root : Path, dir : Path) : Nil
      while dir != root && dir.to_s.starts_with?(root.to_s) && Dir.exists?(dir) && Dir.empty?(dir)
        Dir.delete(dir)
        dir = dir.parent
      end
    end

    private def prune(root : Path) : Nil
      trash = root / TRASH
      return unless Dir.exists?(trash)
      cutoff = Time.utc - KEEP
      Dir.each_child(trash) do |child|
        at = Time.parse_utc(child, STAMP) rescue next
        FileUtils.rm_rf(trash / child) if at < cutoff
      end
    end
  end
end
