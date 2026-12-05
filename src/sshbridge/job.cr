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

    RSYNC = %w(--archive --partial --mkpath --human-readable --info=progress2 --no-inc-recursive)
    # Attempts a transfer gets when the connection drops underneath it.
    MAX_ATTEMPTS = 3
    # rsync and ssh exit codes caused by the connection, not by the transfer.
    NETWORK_EXITS = {10, 12, 30, 35, 255}
    # rsync --info=progress2 line: "  1.23G  45%  12.34MB/s    0:00:12 ..."
    PROGRESS = /^\s*(\S+)\s+(\d+)%\s+(\S+\/s)\s+(\d+:\d\d:\d\d)/

    property id : Int32 = 0
    getter kind : Kind
    getter peer : String
    getter paths : Array(String)
    getter destination : String
    getter command : Array(String)
    property state : State = State::Queued
    property attempts : Int32 = 0
    property created_at : Time = Time.utc
    property started_at : Time?
    property finished_at : Time?
    property retry_at : Time?
    property exit_code : Int32?
    property error : String?
    property transferred : String?
    property percent : Int32?
    property rate : String?
    property eta : String?

    def self.transfer(kind : Kind, peer : String, paths : Array(String), destination : String) : Job
      new(kind, peer, paths, destination, [] of String)
    end

    def self.remote(peer : String, command : Array(String)) : Job
      new(Kind::Run, peer, [] of String, "", command)
    end

    def initialize(@kind : Kind, @peer : String, @paths : Array(String), @destination : String, @command : Array(String))
    end

    def transfer? : Bool
      !kind.run?
    end

    # Program and arguments that carry out the job.
    def argv : Array(String)
      case kind
      in .send? then ["rsync"] + RSYNC + ["-e", SSH.rsh, "--"] + paths + ["#{peer}:#{destination}/"]
      in .get?  then ["rsync"] + RSYNC + ["-e", SSH.rsh, "--"] + paths.map { |path| "#{peer}:#{path}" } + ["#{destination}/"]
      in .run?  then ["ssh"] + SSH.args(["-T", "-o", "BatchMode=yes", "--", peer] + command)
      end
    end

    # Records an rsync progress line; returns false for any other output.
    def progress(line : String) : Bool
      return false unless match = PROGRESS.match(line)
      @transferred, @rate, @eta = match[1], match[3], match[4]
      @percent = match[2].to_i
      true
    end

    def retryable?(code : Int32) : Bool
      transfer? && code.in?(NETWORK_EXITS) && attempts < MAX_ATTEMPTS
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
        error ? "retry #{attempts + 1}/#{MAX_ATTEMPTS} soon (#{error})" : "waiting for #{peer}"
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
