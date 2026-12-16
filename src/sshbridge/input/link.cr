module SSHBridge::Input
  # :nodoc:
  #
  # An ssh connection to `sshbridge input-sink` on one peer. Reports `Router::LinkUp`
  # once the sink is ready and `Router::LinkDown` when the connection ends on
  # its own; `#close` ends it without a report.
  class Link
    enum State
      Connecting
      Ready
      Closed
    end

    CONNECT_TIMEOUT = 10.seconds
    # Bytes waiting for ssh beyond which the link counts as stalled.
    BACKLOG = 64 * 1024

    getter peer : String
    getter state = State::Connecting
    getter last_pong = Time.instant
    # The peer's screen width in logical pixels, once ready.
    getter screen : Int32? = nil
    # Pointer speed factor applied to input sent over this link.
    property scale = 1.0
    @process : Process? = nil
    # `#send` appends to the pending buffer; the writer fiber swaps it with
    # the sending buffer and writes that, so sending never allocates.
    @pending = Bytes.new(BACKLOG)
    @pending_size = 0
    @sending = Bytes.new(BACKLOG)
    # Carries `true` (not nil, which `#receive?` also returns once closed).
    @wake = Channel(Bool).new(1)
    @flushing = false

    def initialize(@peer : String, @messages : Channel(Router::Message))
      spawn run
      spawn timeout
    end

    def ready? : Bool
      @state.ready?
    end

    # Queues a copy of *bytes*; false when the link is closed or `BACKLOG`
    # bytes already wait.
    def send(bytes : Bytes) : Bool
      return false unless ready?
      return false if @pending_size + bytes.size > BACKLOG
      bytes.copy_to(@pending.to_unsafe + @pending_size, bytes.size)
      @pending_size += bytes.size
      unless @flushing
        @flushing = true
        @wake.send(true)
      end
      true
    end

    def close : Nil
      return if @state.closed?
      @state = State::Closed
      @wake.close
      @process.try { |process| process.terminate rescue nil }
    end

    private def run : Nil
      process = Process.new("ssh", ssh_args, input: :pipe, output: :pipe, error: :pipe)
      @process = process
      stderr = IO::Memory.new
      spawn { IO.copy(process.error, stderr) rescue nil }
      output = process.output
      text = [] of String
      until (line = output.gets(chomp: true)).nil? || line.starts_with?(Protocol::NAME)
        text << line.strip unless line.blank?
      end
      if line && (words = line.split) && words[0..1].join(' ') != Protocol::READY
        process.terminate rescue nil
        return finish("#{@peer} runs another sshbridge input version (#{words[0..1].join(' ')}, need #{Protocol::READY}); update it there")
      end
      if line && @state.connecting?
        @screen = line.split[2]?.try(&.to_i?).try { |width| width > 0 ? width : nil }
        @state = State::Ready
        @last_pong = Time.instant
        @messages.send(Router::LinkUp.new(self))
        spawn write(process.input)
        noise = IO::Memory.new
        while byte = output.read_byte
          byte == Protocol::PONG ? (@last_pong = Time.instant) : noise.write_byte(byte)
        end
        text.concat(noise.to_s.lines.map(&.strip).reject(&.empty?))
      end
      process.wait
      finish(reason(text, stderr.to_s))
    rescue ex : IO::Error | File::Error
      finish(ex.message || "connection failed")
    end

    private def timeout : Nil
      sleep CONNECT_TIMEOUT
      finish("timed out connecting") if @state.connecting?
    end

    private def write(input : IO) : Nil
      while @wake.receive?
        while @pending_size > 0
          @pending, @sending = @sending, @pending
          size, @pending_size = @pending_size, 0
          input.write(@sending[0, size])
          input.flush
        end
        @flushing = false
      end
    rescue IO::Error
    end

    private def finish(reason : String) : Nil
      return if @state.closed?
      close
      @messages.send(Router::LinkDown.new(self, reason))
    end

    private def reason(text : Array(String), stderr : String) : String
      lines = text + stderr.lines.map(&.strip).reject(&.empty?)
      lines.reject! { |line| line.starts_with?("Connection to ") && line.ends_with?(" closed.") }
      lines.last? || "connection closed"
    end

    # A connection of its own (not sshbridge's shared one) with a remote
    # terminal, which makes ssh disable Nagle's algorithm, marked as
    # expedited so Wi-Fi sends it ahead of transfers (`SSH.rsh`).
    private def ssh_args : Array(String)
      ["-F", Paths.ssh_config.to_s, "-tt", "-e", "none",
       "-o", "BatchMode=yes", "-o", "ControlPath=none", "-o", "ConnectTimeout=5",
       "-o", "IPQoS=ef",
       "-o", "ServerAliveInterval=2", "-o", "ServerAliveCountMax=3",
       @peer, "sshbridge", "input-sink"]
    end
  end
end
