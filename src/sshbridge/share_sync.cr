require "json"

module SSHBridge
  # :nodoc:
  #
  # One two-way sync of a share between this machine and a peer. Only the
  # machine whose name sorts first runs it, so the two never sync a pair at
  # the same time.
  #
  # The base, saved after each sync, holds every file's state on both sides
  # when they last matched. A side changed a file when its state differs from
  # the base; a change on one side copies over, a delete moves the other
  # side's file to the trash, and changes on both sides with different
  # content keep the older version as a conflict copy.
  class ShareSync
    # What a sync did, seen from the machine that ran it.
    struct Outcome
      include JSON::Serializable

      getter pushed : Int32
      getter pulled : Int32
      getter trashed : Int32
      getter conflicts : Array(String)

      def initialize(@pushed, @pulled, @trashed, @conflicts)
      end

      # The same outcome seen from the peer.
      def mirrored : Outcome
        Outcome.new(@pulled, @pushed, @trashed, @conflicts)
      end

      def to_s(io : IO) : Nil
        io << @pushed << " sent, " << @pulled << " received, " << @trashed << " moved to trash"
        io << ", " << @conflicts.size << " conflict(s)" unless @conflicts.empty?
      end
    end

    alias Base = Hash(String, {FileState, FileState})

    RSYNC = %w(--archive -8 --from0 --files-from=- --partial-dir=.sshbridge-partial --timeout=120
      --compress --compress-choice=zstd --compress-level=1 --backup)

    def initialize(@share : Share, @peer : String, @me : String)
      @stamp = ShareTree.stamp
    end

    def run : Outcome
      base = load_base
      local = ShareTree.scan(@share.root)
      remote = Manifest.from_json(tool("scan"))
      fresh = Base.new
      push = {} of String => FileState
      pull = {} of String => FileState
      here = Edits.new
      there = Edits.new
      unsure = [] of String
      (local.files.keys | remote.files.keys | base.keys).each do |path|
        mine = local.files[path]?
        theirs = remote.files[path]?
        before = base[path]?
        if mine && theirs
          if before
            ours_changed = mine != before[0]
            theirs_changed = theirs != before[1]
            if ours_changed && theirs_changed
              unsure << path
            elsif ours_changed
              push[path] = mine
            elsif theirs_changed
              pull[path] = theirs
            else
              fresh[path] = before
            end
          elsif mine == theirs
            fresh[path] = {mine, theirs}
          else
            unsure << path
          end
        elsif mine
          before && mine == before[0] ? (here.trash[path] = mine) : (push[path] = mine)
        elsif theirs
          before && theirs == before[1] ? (there.trash[path] = theirs) : (pull[path] = theirs)
        end
      end
      conflicts = settle(unsure, local, remote, fresh, push, pull, here, there)

      tool("apply", there.to_json) unless there.empty?
      ShareTree.apply(@share.root, here) unless here.empty?
      failures = [] of String
      transfer(push.keys, "#{local.root}/", "#{@peer}:#{remote.root}/").try { |failure| failures << failure }
      transfer(pull.keys, "#{@peer}:#{remote.root}/", "#{local.root}/").try { |failure| failures << failure }

      unless push.empty? && pull.empty?
        local_now = ShareTree.scan(@share.root).files
        remote_now = Manifest.from_json(tool("scan")).files
        push.each { |path, sent| record(fresh, base, path, sent, local_now[path]?, remote_now[path]?, true) }
        pull.each { |path, sent| record(fresh, base, path, sent, remote_now[path]?, local_now[path]?, false) }
      end
      Files.write(Paths.share_base(@share.name, @peer), fresh.to_json)
      raise Error.new(failures.join("; ")) unless failures.empty?
      Outcome.new(push.size, pull.size, here.trash.size + there.trash.size, conflicts)
    end

    # Compares the content of files both sides changed: equal content counts
    # as synced, different content keeps the older version as a conflict copy
    # next to the newer one on both sides. Returns the conflict copies.
    private def settle(unsure : Array(String), local : Manifest, remote : Manifest, fresh : Base,
                       push : Hash(String, FileState), pull : Hash(String, FileState),
                       here : Edits, there : Edits) : Array(String)
      return [] of String if unsure.empty?
      ours = ShareTree.digest(@share.root, unsure)
      theirs = Hash(String, String).from_json(tool("digest", unsure.to_json))
      unsure.compact_map do |path|
        mine = local.files[path]
        other = remote.files[path]
        if (digest = ours[path]?) && digest == theirs[path]?
          fresh[path] = {mine, other}
          next
        end
        if mine[1] >= other[1]
          copy = ShareTree.conflict_name(path, @peer, @stamp)
          there.renames[path] = copy
          push[path] = mine
          pull[copy] = other
        else
          copy = ShareTree.conflict_name(path, @me, @stamp)
          here.renames[path] = copy
          pull[path] = other
          push[copy] = mine
        end
        copy
      end
    end

    # Adds the base entry for a copied file when the destination now holds
    # what was sent (or the source's newer state); otherwise keeps the old
    # entry so the next sync tries again.
    private def record(fresh : Base, base : Base, path : String, sent : FileState,
                       source : FileState?, target : FileState?, pushed : Bool) : Nil
      sent = source if target && source && target == source
      if target && (target == sent || target == source)
        fresh[path] = pushed ? {sent, target} : {target, sent}
      elsif before = base[path]?
        fresh[path] = before
      end
    end

    # Copies *paths* with rsync. Returns the failure, or nil.
    private def transfer(paths : Array(String), source : String, target : String) : String?
      return if paths.empty?
      error = IO::Memory.new
      args = RSYNC + ["--backup-dir=#{ShareTree::TRASH}/#{@stamp}", "-e", "#{SSH.rsh} -o BatchMode=yes", "--", source, target]
      status = Process.run("rsync", args, input: IO::Memory.new(paths.join('\0')), error: error)
      return if status.success? || status.exit_code == 24
      error.to_s.lines.last?.try(&.lchop("rsync: ")) || "rsync exited #{status.exit_code}"
    end

    # Runs `sshbridge __share ACTION NAME ME` on *peer* and returns its output.
    def self.tool(peer : String, action : String, name : String, me : String, input : String? = nil) : String
      output = IO::Memory.new
      error = IO::Memory.new
      args = SSH.args("-o", "BatchMode=yes", "--", peer, "sshbridge", "__share", action, name, me)
      stdin = input ? IO::Memory.new(input) : Process::Redirect::Close
      status = Process.run("ssh", args, input: stdin, output: output, error: error)
      return output.to_s if status.success?
      raise Error.new(error.to_s.lines.last?.try(&.lchop("sshbridge: ")) || "ssh exited #{status.exit_code}")
    end

    private def tool(action : String, input : String? = nil) : String
      ShareSync.tool(@peer, action, @share.name, @me, input)
    end

    private def load_base : Base
      path = Paths.share_base(@share.name, @peer)
      File.exists?(path) ? Base.from_json(File.read(path)) : Base.new
    rescue JSON::Error
      Base.new
    end
  end
end
