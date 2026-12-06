require "digest/sha256"
require "file_utils"
require "uri"

module SSHBridge
  # :nodoc:
  #
  # Reads and sets the Wayland clipboard through wl-clipboard, and carries
  # copied files to a peer's clipboard.
  module Clipboard
    extend self

    URI_LIST = "text/uri-list"
    # Largest image that is relayed.
    MAX_IMAGE = 32 * 1024 * 1024
    # Pushed file sets a receiving machine keeps.
    KEEP = 3
    # Where pushed files land, relative to the receiving home.
    CACHE = ".cache/sshbridge/clipboard"
    # How often `#push` polls its transfer job.
    POLL = 500.milliseconds

    def available? : Bool
      !Process.find_executable("wl-paste").nil? && !Process.find_executable("wl-copy").nil?
    end

    # Returns the MIME types the clipboard offers, or nil when it is empty or
    # wl-clipboard cannot reach the compositor.
    def types : Array(String)?
      output = IO::Memory.new
      status = Process.run("wl-paste", %w(--list-types), env: env, output: output, error: Process::Redirect::Close)
      status.success? ? output.to_s.lines.map(&.strip).reject(&.empty?) : nil
    rescue File::Error | IO::Error
      nil
    end

    # Returns the local files the clipboard holds, or nil when it holds none.
    def files(types : Array(String)? = self.types) : Array(String)?
      return nil unless types && types.includes?(URI_LIST)
      list = read(URI_LIST, 1024 * 1024) || return
      paths = String.new(list).lines.map(&.strip).reject { |line| line.empty? || line.starts_with?('#') }
      return nil if paths.empty? || !paths.all?(&.starts_with?("file://"))
      paths.map { |uri| URI.decode(URI.parse(uri).path).rchop('/') }
    rescue URI::Error
      nil
    end

    # Returns the image type to relay among *types*, PNG first.
    def image_type(types : Array(String)) : String?
      types.includes?("image/png") ? "image/png" : types.find(&.starts_with?("image/"))
    end

    # Returns the clipboard's content as *mime*, or nil when it is unavailable
    # or larger than *limit* bytes.
    def read(mime : String, limit : Int32) : Bytes?
      data = IO::Memory.new
      process = Process.new("wl-paste", ["--no-newline", "--type", mime], env: env,
        output: Process::Redirect::Pipe, error: Process::Redirect::Close)
      IO.copy(process.output, data, limit + 1)
      process.output.close
      status = process.wait
      status.success? && data.size <= limit ? data.to_slice : nil
    rescue File::Error | IO::Error
      nil
    end

    # Puts *data* on the clipboard as *mime*; false when wl-copy failed.
    def write(mime : String, data : Bytes | String) : Bool
      Process.run("wl-copy", ["--type", mime], env: env, input: IO::Memory.new(data),
        output: Process::Redirect::Close, error: Process::Redirect::Close).success?
    rescue File::Error | IO::Error
      false
    end

    def digest(data : Bytes | String) : String
      Digest::SHA256.hexdigest(data)
    end

    # Copies the files on the clipboard to *peer* and puts them on its
    # clipboard. Returns the message to print.
    def push(peer : String) : String
      PeerStore.load.fetch(peer)
      raise Error.new("the clipboard relay is off (clipboard: false in #{Paths.config_file})") unless Config.load.clipboard
      raise Error.new("wl-clipboard is not installed") unless available?
      paths = files || return "the clipboard holds no files"
      id = set_id(paths)
      return "the clipboard's files are already on #{peer}" if pushed(peer) == id
      directory = "#{CACHE}/#{id}"
      transfer(Job.transfer(Job::Kind::Send, peer, paths, directory, all: true))
      remote = paths.map { |path| "#{directory}/#{File.basename(path)}" }
      if failure = RelayMessage.new(:files, Config.load.name, paths: remote).deliver(peer)
        raise Error.new("#{peer}: cannot set its clipboard: #{failure}")
      end
      record_push(peer, id)
      "#{paths.size} file(s) on #{peer}'s clipboard"
    end

    # Has *peer* push the files on its clipboard to this machine; returns its
    # report.
    def pull(peer : String) : String
      PeerStore.load.fetch(peer)
      args = SSH.args("-o", "BatchMode=yes", "--", peer, "sshbridge", "clipboard", "push", Config.load.name)
      output, error = IO::Memory.new, IO::Memory.new
      status = Process.run("ssh", args, output: output, error: error)
      unless status.success?
        reason = error.to_s.lines.map(&.strip).reject(&.empty?).last? || "exit #{status.exit_code}"
        raise Error.new("#{peer}: #{reason.lchop("sshbridge: ")}")
      end
      output.to_s.strip
    end

    # Puts files *from* pushed into the cache on this machine's clipboard and
    # drops older sets. Paths outside the cache are refused.
    def receive(from : String, paths : Array(String)) : Bool
      return false if paths.empty?
      cache = Path.home / CACHE
      local = paths.map do |path|
        return false unless path.starts_with?("#{CACHE}/") && !path.split('/').includes?("..")
        (Path.home / path).to_s
      end
      directory = Path[local.first].parent
      File.touch(directory) if Dir.exists?(directory)
      prune(cache)
      record_push(from, set_id(local))
      write(URI_LIST, local.join { |path| "file://#{URI.encode_path(path)}\r\n" })
    end

    # Identifies a set of files by their paths, sizes and modification times,
    # so an edited file is pushed again.
    private def set_id(paths : Array(String)) : String
      stamp = paths.join('\n') do |path|
        info = File.info?(path)
        "#{path}\t#{info.try(&.size)}\t#{info.try(&.modification_time.to_unix_ms)}"
      end
      digest(stamp)[0, 16]
    end

    private def pushed(peer : String) : String?
      path = Paths.state_dir / "clipboard" / peer
      File.exists?(path) ? File.read(path).strip : nil
    end

    private def record_push(peer : String, id : String) : Nil
      Files.write(Paths.state_dir / "clipboard" / peer, id)
    end

    private def prune(cache : Path) : Nil
      return unless Dir.exists?(cache)
      sets = Dir.children(cache).map { |name| cache / name }.select { |path| Dir.exists?(path) }
      sets.sort_by! { |path| File.info(path).modification_time }.reverse!
      sets[KEEP..]?.try &.each { |path| FileUtils.rm_rf(path) }
    end

    # Submits *job* to the daemon and waits until it ends; raises when it
    # did not finish.
    private def transfer(job : Job) : Nil
      reply = JSON.parse(Control.request("submit", job: job.to_json))
      job = Job.from_json(reply["job"].to_json)
      while job.state.active?
        sleep POLL
        job = Job.from_json(Control.request("job", id: job.id))
      end
      return if job.state.done?
      raise Error.new("job #{job.id} #{job.state.to_s.downcase}: #{job.error || "see sshbridge logs"}")
    end

    # Points wl-clipboard at the session's compositor when the caller's
    # environment lacks it (systemd services, ssh sessions).
    private def env : Hash(String, String)?
      return nil if ENV["WAYLAND_DISPLAY"]?.presence
      runtime = ENV["XDG_RUNTIME_DIR"]?.presence || "/run/user/#{LibC.getuid}"
      socket = Dir.children(runtime).select(&.matches?(/\Awayland-\d+\z/)).min?
      socket ? {"WAYLAND_DISPLAY" => socket, "XDG_RUNTIME_DIR" => runtime} : nil
    rescue File::Error
      nil
    end
  end
end
