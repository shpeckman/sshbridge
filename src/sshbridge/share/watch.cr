module SSHBridge
  lib LibInotify
    fun inotify_init1(flags : Int32) : Int32
    fun inotify_add_watch(fd : Int32, path : UInt8*, mask : UInt32) : Int32
  end

  # Reports changes below a share's directory through inotify. Directories
  # sshbridge never syncs (`.git`, the trash, partial transfers) are not
  # watched.
  private class ShareWatch
    NONBLOCK =         0o4000
    CLOEXEC  =      0o2000000
    ATTRIB   =        0x4_u32
    WRITTEN  =        0x8_u32
    MOVED    =       0xc0_u32
    CREATE   =      0x100_u32
    DELETE   =      0x200_u32
    OVERFLOW =     0x4000_u32
    IGNORED  =     0x8000_u32
    ONLY_DIR = 0x01000000_u32
    IS_DIR   = 0x40000000_u32
    MASK     = ATTRIB | WRITTEN | MOVED | CREATE | DELETE | ONLY_DIR
    SKIP     = {".git", ShareTree::TRASH, ShareTree::PARTIAL}

    @io : IO::FileDescriptor
    @dirs = {} of Int32 => Path
    @full = false

    def initialize(@root : Path, &@changed : ->)
      fd = LibInotify.inotify_init1(NONBLOCK | CLOEXEC)
      raise RuntimeError.from_errno("inotify_init1") if fd < 0
      @io = IO::FileDescriptor.new(fd)
      # Crystal makes descriptors of unknown type (inotify) blocking; a
      # blocking read would stall the whole daemon, input sharing included.
      IO::FileDescriptor.set_blocking(fd, false)
    end

    def start : Nil
      add(@root)
      spawn run
    end

    def stop : Nil
      @io.close
    end

    private def run : Nil
      buffer = Bytes.new(64 * 1024)
      loop do
        count = @io.read(buffer)
        break if count == 0
        relevant = false
        offset = 0
        while offset + 16 <= count
          wd = IO::ByteFormat::SystemEndian.decode(Int32, buffer[offset, 4])
          mask = IO::ByteFormat::SystemEndian.decode(UInt32, buffer[offset + 4, 4])
          length = IO::ByteFormat::SystemEndian.decode(UInt32, buffer[offset + 12, 4]).to_i
          name = String.new(buffer[offset + 16, length]).rstrip('\0')
          offset += 16 + length
          relevant = true if mask & OVERFLOW != 0
          next @dirs.delete(wd) if mask & IGNORED != 0
          next if SKIP.includes?(name)
          relevant = true
          if mask & IS_DIR != 0 && mask & (CREATE | MOVED) != 0
            @dirs[wd]?.try { |dir| add(dir / name) }
          end
        end
        @changed.call if relevant
      end
    rescue IO::Error
    end

    private def add(dir : Path) : Nil
      return unless Dir.exists?(dir)
      wd = LibInotify.inotify_add_watch(@io.fd, dir.to_s, MASK)
      if wd < 0
        Log.warn { "share watch #{dir}: #{Errno.value.message}; raise fs.inotify.max_user_watches" } unless @full
        @full = true
        return
      end
      @dirs[wd] = dir
      Dir.each_child(dir) do |child|
        next if SKIP.includes?(child)
        path = dir / child
        add(path) if File.info?(path, follow_symlinks: false).try(&.directory?)
      end
    rescue File::Error
    end
  end
end
