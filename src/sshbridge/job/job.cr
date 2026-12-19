require "json"

module SSHBridge
  # :nodoc:
  #
  # A background transfer or remote command that the daemon runs and tracks.
  class Job
    include JSON::Serializable

    enum Kind
      Send
      Get
      Run
    end

    enum State
      Queued
      Running
      Done
      Failed
      Cancelled
      Interrupted

      def active? : Bool
        queued? || running?
      end
    end

    RSYNC = %w(--archive --partial-dir=.sshbridge-partial --mkpath --human-readable --timeout=120 --no-inc-recursive)
    # Progress and file-list counts while the job runs.
    PROGRESS_INFO = %w(--info=flist2,progress2)
    # Names each file instead, for `--dry-run`.
    LIST_INFO = %w(--dry-run --out-format=%n%L --info=del1)
    # Worth its CPU off the LAN only.
    COMPRESS = %w(--compress --compress-choice=zstd --compress-level=1)
    # Git metadata never moves unless `all` is set.
    GIT_DIR = "--exclude=.git"
    # Skips what .gitignore files exclude when the sending side has no git.
    GITIGNORE = "--filter=:- .gitignore"
    # Where `delete` moves deleted and overwritten files, in the destination.
    TRASH = ShareTree::TRASH
    # Consecutive attempts without progress before a dropped job fails.
    MAX_ATTEMPTS = 3
    # An attempt that ran this long counts as progress even without output.
    STEADY = 60.seconds
    # rsync and ssh exit codes caused by the connection, not by the transfer.
    NETWORK_EXITS = {10, 12, 30, 35, 255}
    # ssh's exit code when it could not reach the peer or lost it.
    SSH_FAILURE = 255
    # rsync --info=progress2 line: "  1.23G  45%  12.34MB/s    0:00:12 ..."
    PROGRESS = /^\s*(\S+)\s+(\d+)%\s+(\S+\/s)\s+(\d+:\d\d:\d\d)/
    # rsync --info=flist2 line while it builds the file list: " 1200 files..."
    SCANNING = /^\s*(\d+) files\.\.\./
    # rsync's error for a source that does not exist.
    MISSING = /link_stat "(.+)" failed: No such file or directory/
    # Directory on the peer, relative to its home, holding detached runs.
    RUNS = ".local/state/sshbridge/runs"
    # Stderr line the runner prints once the remote command has ended.
    EXIT_MARKER = "SSHBRIDGE_EXIT="

    # Longest `title` kept, so tables and notifications stay readable.
    TITLE_MAX = 120

    # Starts the command once (the log is created atomically, so a reattach
    # never starts it twice) in its own session that survives ssh, then
    # follows its log from byte $3 until it ends and reports the exit status.
    # Arguments: $1 run path, $2 command line for the login shell, $3 offset.
    RUNNER = <<-'SH'
      b=$1 offset=$3
      mkdir -p "${b%/*}" || exit 120
      if (set -C; : >"$b.log") 2>/dev/null; then
        find "${b%/*}" -type f -mtime +7 -delete 2>/dev/null
        detach=nohup; command -v setsid >/dev/null && detach=setsid
        $detach sh -c 'echo $$ >"$1.pid"; "${SHELL:-sh}" -c "$2" </dev/null >>"$1.log" 2>&1; echo $? >"$1.exit"' \
          sshbridge "$b" "$2" </dev/null >/dev/null 2>&1 &
      fi
      i=0
      until [ -s "$b.pid" ]; do
        i=$((i + 1))
        [ $i -gt 100 ] && { echo "sshbridge: remote command did not start" >&2; exit 120; }
        sleep 0.1
      done
      tail -c +$((offset + 1)) -f --pid="$(cat "$b.pid")" "$b.log"
      code=$(cat "$b.exit" 2>/dev/null)
      echo "SSHBRIDGE_EXIT=${code:-lost}" >&2
      SH

    # Stops a detached run's process group. Argument: $1 run path.
    KILLER = <<-'SH'
      p=$(cat "$1.pid" 2>/dev/null) || exit 0
      kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null
      exit 0
      SH

    property id : Int32 = 0
    getter kind : Kind
    getter peer : String
    getter paths : Array(String)
    getter destination : String
    getter command : Array(String)
    # What `label` shows instead of a run's command.
    getter title : String?
    # Whether transfers include files excluded by .gitignore.
    getter all : Bool = false
    # Whether transfers delete destination files the source lacks.
    getter delete : Bool = false
    # Whether the destination names the copy itself rather than a directory
    # to copy into (scp style: one source, no trailing slash).
    getter named : Bool = false
    # Trash directory below the destination for `delete`, fixed at creation
    # so retries reuse it.
    getter trash : String?
    property state : State = State::Queued
    property attempts : Int32 = 0
    # Consecutive attempts that dropped without progress.
    property failures : Int32 = 0
    property created_at : Time = Time.utc
    property started_at : Time?
    property finished_at : Time?
    property attempt_at : Time?
    property retry_at : Time?
    property exit_code : Int32?
    property error : String?
    property transferred : String?
    property percent : Int32?
    property rate : String?
    property eta : String?
    # Files listed so far while rsync builds its file list.
    property scanned : Int32?
    # Paths git ignores that a transfer left out.
    property skipped : Int32?
    # Path of a detached run on the peer, relative to its home.
    property remote : String?
    # Bytes of a run's output received so far; a reattach resumes there.
    property received : Int64 = 0
    @[JSON::Field(ignore: true)]
    @baseline : Int64 = 0

    def self.transfer(kind : Kind, peer : String, paths : Array(String), destination : String,
                      all : Bool = false, delete : Bool = false, named : Bool = false) : Job
      new(kind, peer, paths, destination, [] of String, all, delete, named)
    end

    # *title* stands for *command* in `label`, on one line.
    def self.remote(peer : String, command : Array(String), title : String? = nil) : Job
      line = title.try(&.split.join(' ').presence)
      line = "#{line[0, TITLE_MAX - 1]}…" if line && line.size > TITLE_MAX
      new(Kind::Run, peer, [] of String, "", command, title: line)
    end

    def initialize(@kind : Kind, @peer : String, @paths : Array(String), @destination : String,
                   @command : Array(String), @all : Bool = false, @delete : Bool = false, @named : Bool = false, @title : String? = nil)
      @trash = "#{TRASH}/#{ShareTree.stamp}" if delete
    end

    # Returns a new job doing the same work, without this one's state or history.
    def fresh : Job
      Job.new(kind, peer, paths, destination, command, all, delete, named, title)
    end

    def transfer? : Bool
      !kind.run?
    end

    # Whether *other* asks for the same work.
    def same?(other : Job) : Bool
      {kind, peer, paths, destination, command, all, delete, named} ==
        {other.kind, other.peer, other.paths, other.destination, other.command, other.all, other.delete, other.named}
    end

    # Program and arguments that carry out the job. *excludes* is the file
    # `Ignored.write` produced (nil: rsync reads .gitignore files itself);
    # *dry_run* lists what a transfer would change instead.
    def argv(excludes : Path? = nil, compress : Bool = true, dry_run : Bool = false) : Array(String)
      target = named ? destination : "#{destination}/"
      case kind
      in .send? then rsync(excludes, compress, dry_run) + paths + ["#{peer}:#{target}"]
      in .get?  then rsync(excludes, compress, dry_run) + paths.map { |path| "#{peer}:#{path}" } + [target]
      in .run?
        script = remote.try { |path| ["sh", "-c", RUNNER, "sshbridge", path, SSH.command(command), received.to_s] }
        ["ssh"] + SSH.args("-T", "-o", "BatchMode=yes", "--", peer, script ? script.join(' ') { |word| SSH.quote(word) } : SSH.command(command))
      end
    end

    # ssh invocation that stops a detached run on the peer, if there is one.
    def kill_argv : Array(String)?
      path = remote || return
      ["ssh"] + SSH.args("-T", "-o", "BatchMode=yes", "--", peer, ["sh", "-c", KILLER, "sshbridge", path].join(' ') { |word| SSH.quote(word) })
    end

    # Resets per-attempt progress before the job (re)starts.
    def begin_attempt(now : Time = Time.utc) : Nil
      @attempts += 1
      @attempt_at = now
      @retry_at = nil
      @baseline = received
      @transferred = @rate = @eta = nil
      @scanned = nil
    end

    # Records an rsync progress or file-list line; returns false for any
    # other output.
    def progress(line : String) : Bool
      if match = PROGRESS.match(line)
        @transferred, @rate, @eta = match[1], match[3], match[4]
        @percent = match[2].to_i
      elsif match = SCANNING.match(line)
        @scanned = match[1].to_i
      else
        return false
      end
      true
    end

    # Rewrites a failed transfer's first stderr line into a plain message.
    def explain(error : String?) : String?
      return error unless transfer? && error
      match = MISSING.match(error) || return error
      "#{kind.get? ? "#{peer}:" : ""}#{match[1]}: no such file or directory"
    end

    # Whether the current attempt moved data or ran for `STEADY`.
    def progressed?(now : Time = Time.utc) : Bool
      return true if attempt_at.try { |at| now - at >= STEADY }
      kind.run? ? received > @baseline : !!transferred.try(&.match(/[1-9]/))
    end

    # Counts a dropped attempt and returns whether the job should retry.
    def retry?(code : Int32, now : Time = Time.utc) : Bool
      return false unless kind.run? ? code == SSH_FAILURE && remote : code.in?(NETWORK_EXITS)
      @failures = progressed?(now) ? 1 : failures + 1
      failures < MAX_ATTEMPTS
    end

    def label : String
      case kind
      in .send? then "send #{names} → #{peer}:#{destination}"
      in .get?  then "get #{peer}:#{names} → #{destination}"
      in .run?  then "run #{peer}: #{title || command.join(' ')}"
      end
    end

    # One-line progress or outcome for tables and notifications.
    def detail(now : Time = Time.utc) : String
      case state
      in .queued?
        error ? "retry #{failures + 1}/#{MAX_ATTEMPTS} soon (#{error})" : "waiting for #{peer}"
      in .running?
        if kind.run?
          "running #{elapsed(now)}"
        else
          percent.try { |value| "#{value}%  #{rate}  eta #{eta}" } || scanned.try { |count| "scanning #{count} files" } || "starting"
        end
      in .done?
        transfer? ? "#{transferred || "0"} in #{elapsed(now)}#{ignored}" : "exit 0 in #{elapsed(now)}"
      in .failed?
        error || "exit #{exit_code}"
      in .cancelled?, .interrupted?
        ""
      end
    end

    # Note on paths git ignored, for `#detail` and dry runs.
    def ignored : String
      count = skipped || return ""
      count > 0 ? ", #{count} ignored by git (-a includes them)" : ""
    end

    private def rsync(excludes : Path?, compress : Bool, dry_run : Bool) : Array(String)
      args = ["rsync"] + RSYNC
      args.concat(dry_run ? LIST_INFO : PROGRESS_INFO)
      args.concat(COMPRESS) if compress
      unless all
        args << GIT_DIR
        args.concat(excludes ? ["--from0", "--exclude-from=#{excludes}"] : [GITIGNORE])
      end
      trash.try { |dir| args.concat(["--delete", "--backup", "--backup-dir=#{dir}", "--exclude=/#{TRASH}/"]) }
      args + ["-e", SSH.rsh, "--"]
    end

    private def elapsed(now : Time) : String
      started = started_at || return "0s"
      Format.duration((finished_at || now) - started)
    end

    private def names : String
      first = Path[paths.first].basename
      paths.size > 1 ? "#{first} +#{paths.size - 1}" : first
    end
  end
end
