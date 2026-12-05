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

    RSYNC = %w(--archive --partial-dir=.sshbridge-partial --mkpath --human-readable --timeout=120
               --info=progress2 --no-inc-recursive --compress --compress-choice=zstd --compress-level=1)
    # Skips what the sending side's .gitignore files exclude.
    GITIGNORE = "--filter=:- .gitignore"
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
    # Directory on the peer, relative to its home, holding detached runs.
    RUNS = ".local/state/sshbridge/runs"
    # Stderr line the runner prints once the remote command has ended.
    EXIT_MARKER = "SSHBRIDGE_EXIT="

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
    # Whether transfers include files excluded by .gitignore.
    getter all : Bool = false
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
    # Path of a detached run on the peer, relative to its home.
    property remote : String?
    # Bytes of a run's output received so far; a reattach resumes there.
    property received : Int64 = 0
    @[JSON::Field(ignore: true)]
    @baseline : Int64 = 0

    def self.transfer(kind : Kind, peer : String, paths : Array(String), destination : String, all : Bool = false) : Job
      new(kind, peer, paths, destination, [] of String, all)
    end

    def self.remote(peer : String, command : Array(String)) : Job
      new(Kind::Run, peer, [] of String, "", command)
    end

    def initialize(@kind : Kind, @peer : String, @paths : Array(String), @destination : String,
                   @command : Array(String), @all : Bool = false)
    end

    def transfer? : Bool
      !kind.run?
    end

    # Whether *other* asks for the same work.
    def same?(other : Job) : Bool
      {kind, peer, paths, destination, command, all} == {other.kind, other.peer, other.paths, other.destination, other.command, other.all}
    end

    # Program and arguments that carry out the job.
    def argv : Array(String)
      case kind
      in .send? then rsync + paths + ["#{peer}:#{destination}/"]
      in .get?  then rsync + paths.map { |path| "#{peer}:#{path}" } + ["#{destination}/"]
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
    end

    # Records an rsync progress line; returns false for any other output.
    def progress(line : String) : Bool
      return false unless match = PROGRESS.match(line)
      @transferred, @rate, @eta = match[1], match[3], match[4]
      @percent = match[2].to_i
      true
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
      in .run?  then "run #{peer}: #{command.join(' ')}"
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
          percent.try { |value| "#{value}%  #{rate}  eta #{eta}" } || "starting"
        end
      in .done?
        transfer? ? "#{transferred || "0"} in #{elapsed(now)}" : "exit 0 in #{elapsed(now)}"
      in .failed?
        error || "exit #{exit_code}"
      in .cancelled?, .interrupted?
        ""
      end
    end

    private def rsync : Array(String)
      args = ["rsync"] + RSYNC
      args << GITIGNORE unless all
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
