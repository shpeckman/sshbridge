module SSHBridge::Input
  # :nodoc:
  #
  # `sshbridge input-sink`: runs on the receiving peer under ssh with a forced
  # terminal (for TCP_NODELAY), replays the frames of `Protocol` through
  # uinput devices and exits when the stream ends or goes silent.
  module Sink
    extend self

    # Without a frame for this long the sender is gone: release everything.
    STALL = 3.seconds
    # Without a frame for this long, exit.
    TIMEOUT = 30.seconds

    def run : Nil
      input = STDIN
      input.raw! if input.tty?
      STDOUT.print Protocol::READY, ' ', Screen.width || 0, '\n'
      STDOUT.flush
      devices = {} of UInt16 => Uinput
      clock = Clock.new
      spawn watchdog(devices)
      begin
        loop do
          kind = input.read_byte || break
          @@last = Time.instant
          frame(input, kind, devices, clock)
        end
      rescue IO::EOFError
      ensure
        devices.each_value(&.close)
        @@edge.try &.close
      end
    end

    @@edge : Edge? = nil
    @@side = Edge::Side::Left

    # Tells the sender the pointer left through the watched side; the watch
    # ends there.
    private def leave(side : Edge::Side, position : Int32) : Nil
      @@edge.try &.watch(Set(Edge::Side).new)
      frame = IO::Memory.new
      Protocol.leave(frame, position)
      STDOUT.write(frame.to_slice)
      STDOUT.flush
    end

    private def frame(input : IO, kind : UInt8, devices : Hash(UInt16, Uinput), clock : Clock) : Nil
      format = Protocol::FORMAT
      case kind
      when Protocol::TIME
        clock.capture(input.read_bytes(UInt64, format))
      when Protocol::EVENT
        id = input.read_bytes(UInt16, format)
        type = input.read_bytes(UInt16, format)
        code = input.read_bytes(UInt16, format)
        value = input.read_bytes(Int32, format)
        devices[id]?.try &.write(type, code, value, clock.time)
      when Protocol::PING
        STDOUT.write_byte(Protocol::PONG)
        STDOUT.flush
      when Protocol::RELEASE
        devices.each_value(&.release)
        @@edge.try &.watch(Set(Edge::Side).new)
      when Protocol::EDGE
        @@side = Edge::Side.from_value?(input.read_byte || raise IO::EOFError.new) ||
                 raise Error.new("protocol error: unknown side")
        @@edge ||= Edge.new(->leave(Edge::Side, Int32))
      when Protocol::ARRIVE
        position = input.read_bytes(Int32, format)
        if edge = @@edge
          edge.watch({@@side})
          edge.move(@@side, position) unless position < 0
        end
      when Protocol::DEVICE
        id = input.read_bytes(UInt16, format)
        size = input.read_bytes(UInt32, format)
        caps = Caps.from_json(input.read_string(size))
        devices.delete(id).try(&.close)
        devices[id] = Uinput.new(caps)
      when Protocol::REMOVE
        devices.delete(input.read_bytes(UInt16, format)).try(&.close)
      else
        raise Error.new("protocol error: unknown frame #{kind}")
      end
    end

    @@last = Time.instant

    # Maps the sender's capture times onto this machine's CLOCK_MONOTONIC so
    # frames keep their original spacing when the network delivers them in
    # bursts; libinput otherwise sees microsecond gaps, discards touchpad
    # motion as jumps and misjudges pointer speed. The offset is the smallest
    # seen (the fastest delivery); stamps never lie in the future or go
    # backwards, and the offset is taken anew once stamps lag `MAX_LAG`
    # behind (clock drift, a pause or a jump of the sender's clock).
    class Clock
      MAX_LAG = 50_000_i64 # µs

      getter time = LibInput::TimeVal.new
      @offset : Int64? = nil
      @last = 0_i64

      def capture(remote : UInt64, now : Int64 = Clock.now) : Nil
        if remote == 0
          @time = LibInput::TimeVal.new
          return
        end
        remote = remote.to_i64!
        offset = now - remote
        @offset = offset if (current = @offset).nil? || offset < current || offset - current > MAX_LAG
        stamp = (remote + @offset.not_nil!).clamp(@last, now)
        @last = stamp
        @time = LibInput::TimeVal.new(sec: stamp // 1_000_000, usec: stamp % 1_000_000)
      end

      # Microseconds on CLOCK_MONOTONIC, the clock uinput timestamps use.
      def self.now : Int64
        LibC.clock_gettime(LibC::CLOCK_MONOTONIC, out spec)
        spec.tv_sec.to_i64 * 1_000_000 + spec.tv_nsec.to_i64 // 1_000
      end
    end

    private def watchdog(devices : Hash(UInt16, Uinput)) : Nil
      loop do
        sleep 1.second
        silent = Time.instant - @@last
        devices.each_value(&.release) if silent > STALL
        if silent > TIMEOUT
          devices.each_value(&.close)
          exit 0
        end
      end
    end
  end
end
