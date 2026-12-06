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
      spawn watchdog(devices)
      begin
        loop do
          kind = input.read_byte || break
          @@last = Time.instant
          frame(input, kind, devices)
        end
      rescue IO::EOFError
      ensure
        devices.each_value(&.close)
      end
    end

    private def frame(input : IO, kind : UInt8, devices : Hash(UInt16, Uinput)) : Nil
      format = Protocol::FORMAT
      case kind
      when Protocol::EVENT
        id = input.read_bytes(UInt16, format)
        type = input.read_bytes(UInt16, format)
        code = input.read_bytes(UInt16, format)
        value = input.read_bytes(Int32, format)
        devices[id]?.try &.write(type, code, value)
      when Protocol::PING
        STDOUT.write_byte(Protocol::PONG)
        STDOUT.flush
      when Protocol::RELEASE
        devices.each_value(&.release)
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
