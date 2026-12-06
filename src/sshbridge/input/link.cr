module SSHBridge::Input
  # :nodoc:
  #
  # An ssh connection to `sshbridge input-sink` on one peer. Reports `Router::LinkUp`
  # once the sink is ready, `Router::Leave` when the pointer leaves the peer
  # through its watched screen edge and `Router::LinkDown` when the
  # connection ends on its own; `#close` ends it without a report.
  class Link
    enum State
      Connecting
      Ready
      Closed
    end

    CONNECT_TIMEOUT = 10.seconds
    QUEUE           = 1024

    getter peer : String
    getter state = State::Connecting
    getter last_pong = Time.instant
    # The peer's screen width in logical pixels, once ready.
    getter screen : Int32? = nil
    # Pointer speed factor applied to input sent over this link.
    property scale = 1.0
    @output = Channel(Bytes).new(QUEUE)
    @process : Process? = nil

    def initialize(@peer : String, @messages : Channel(Router::Message))
      spawn run
      spawn timeout
    end

    def ready? : Bool
      @state.ready?
    end

    # Queues *bytes*; false when the link is closed or its queue is full.
    def send(bytes : Bytes) : Bool
      return false unless ready?
      select
      when @output.send(bytes) then true
      else
        false
      end
    rescue Channel::ClosedError
      false
    end

    def close : Nil
      return if @state.closed?
      @state = State::Closed
      @output.close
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
          case byte
          when Protocol::PONG
            @last_pong = Time.instant
          when Protocol::LEAVE
            position = output.read_bytes(UInt16, Protocol::FORMAT).to_i
            @messages.send(Router::Leave.new(self, position))
          else
            noise.write_byte(byte)
          end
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
      while bytes = @output.receive?
        input.write(bytes)
        input.flush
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
    # terminal, which makes ssh disable Nagle's algorithm.
    private def ssh_args : Array(String)
      ["-F", Paths.ssh_config.to_s, "-tt", "-e", "none",
       "-o", "BatchMode=yes", "-o", "ControlPath=none", "-o", "ConnectTimeout=5",
       "-o", "ServerAliveInterval=2", "-o", "ServerAliveCountMax=3",
       @peer, "sshbridge", "input-sink"]
    end
  end
end
