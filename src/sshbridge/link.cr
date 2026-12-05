module SSHBridge
  # Supervises one OpenSSH master connection to a paired peer, reconnecting
  # with exponential backoff whenever it drops.
  private class Link
    enum State
      Connecting
      Connected
      Retrying
    end

    BACKOFF_MIN = 1.second
    BACKOFF_MAX = 30.seconds
    STABLE      = 60.seconds
    PROBE_EVERY = 30.seconds
    POLL        = 500.milliseconds

    getter name : String
    getter state = State::Connecting
    getter since = Time.utc
    getter latency : Time::Span?
    getter error : String?

    @process : Process?
    @connected_at : Time?
    @stopped = false
    @wake = Channel(Nil).new(1)

    getter forwards : Array(Forward)

    def initialize(@name : String, @forwards : Array(Forward) = [] of Forward)
    end

    def start : Nil
      spawn supervise
    end

    # Cuts a pending backoff short, e.g. when the peer reappears.
    def wake : Nil
      select
      when @wake.send(nil)
      else
      end
    end

    def stop : Nil
      @stopped = true
      terminate
      wake
    end

    private def supervise : Nil
      backoff = BACKOFF_MIN
      until @stopped
        session
        break if @stopped
        backoff = stable? ? BACKOFF_MIN : {backoff * 2, BACKOFF_MAX}.min
        transition(State::Retrying)
        rest(backoff)
      end
    end

    private def session : Nil
      socket = Paths.master_socket(@name)
      File.delete?(socket)
      @connected_at = nil
      transition(State::Connecting)
      options = %w(-M -N -o ControlMaster=yes -o BatchMode=yes -o ConnectTimeout=10 -o ExitOnForwardFailure=no)
      process = Process.new("ssh", SSH.args(options + @forwards.flat_map(&.ssh_args) + ["--", @name]),
        input: Process::Redirect::Close, output: Process::Redirect::Close, error: Process::Redirect::Pipe)
      @process = process
      exited = Channel(Nil).new
      spawn do
        capture(process.error)
        process.wait
        exited.send(nil)
      end
      watch(socket, exited)
    ensure
      @process = nil
      @latency = nil
    end

    private def watch(socket : Path, exited : Channel(Nil)) : Nil
      next_probe = Time.utc
      loop do
        select
        when exited.receive
          return
        when timeout(POLL)
          if @state.connecting? && File.exists?(socket)
            transition(State::Connected)
            @connected_at = Time.utc
            @error = nil
            Log.info { "#{@name}: connected" }
          end
          if @state.connected? && Time.utc >= next_probe
            probe
            next_probe = Time.utc + PROBE_EVERY
          end
        end
      end
    end

    private def capture(io : IO) : Nil
      io.each_line do |line|
        line = line.strip
        next if line.empty?
        @error = line
        Log.warn { "#{@name}: #{line}" }
      end
    end

    # Round trip of a command over the master connection.
    private def probe : Nil
      status = nil
      elapsed = Time.measure do
        status = Process.run("ssh", SSH.args("-o", "BatchMode=yes", "--", @name, "true"))
      end
      @latency = status.try(&.success?) ? elapsed : nil
    end

    private def stable? : Bool
      at = @connected_at
      !at.nil? && Time.utc - at >= STABLE
    end

    private def rest(span : Time::Span) : Nil
      select
      when @wake.receive
      when timeout(span)
      end
    end

    private def transition(state : State) : Nil
      @state = state
      @since = Time.utc
    end

    private def terminate : Nil
      @process.try &.terminate
    rescue RuntimeError
      # already exited
    end
  end
end
