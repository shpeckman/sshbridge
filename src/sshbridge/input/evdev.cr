module SSHBridge::Input
  # :nodoc:
  #
  # A local /dev/input/event* device: its capabilities, exclusive grab and
  # event stream.
  class Evdev
    # Physical path sshbridge gives its uinput devices, so they are never
    # captured again.
    PHYS = "sshbridge"

    getter path : String
    getter caps : Caps
    getter? grabbed = false
    @buffer = Bytes.new(Linux::EVENT_SIZE)

    def initialize(@path : String)
      @file = File.new(path, "r")
      @caps = uninitialized Caps
      begin
        @caps = read_caps
        clock = LibC::CLOCK_MONOTONIC
        Linux.ioctl(fd, Linux::EVIOCSCLOCKID, pointerof(clock), "EVIOCSCLOCKID")
      rescue ex
        @file.close
        raise ex
      end
    end

    # Whether sshbridge captures this device: a keyboard, pointer or touchpad
    # whose name contains one of *names* (any when empty) and that is not one
    # of sshbridge's own virtual devices.
    def capture?(names : Array(String)) : Bool
      return false unless @caps.kind
      return false if phys.starts_with?(PHYS)
      name = @caps.name.downcase
      names.empty? || names.any? { |part| name.includes?(part.downcase) }
    end

    def kind : Caps::Kind
      @caps.kind.not_nil!
    end

    def fd : Int32
      @file.fd
    end

    def phys : String
      string(Linux.eviocgphys(256), "EVIOCGPHYS")
    rescue RuntimeError
      ""
    end

    # Whether any key or button is down right now.
    def keys_down? : Bool
      key_state.any? { |byte| byte != 0 }
    end

    # The key and button codes that are down right now.
    def keys : Set(UInt16)
      keys = Set(UInt16).new
      key_state.each_with_index do |byte, index|
        8.times { |bit| keys << (index * 8 + bit).to_u16 if byte.bit(bit) == 1 }
      end
      keys
    end

    private def key_state : Bytes
      buffer = Bytes.new(Linux::KEY_MAX // 8 + 1)
      Linux.ioctl(fd, Linux.eviocgkey(buffer.size), buffer.to_unsafe, "EVIOCGKEY")
      buffer
    end

    # The current absolute-axis state as events ending in `SYN_REPORT`, so a
    # copy of the device that missed events (a peer's while input was local,
    # the local clone while it was remote) catches up: every slot's values,
    # then the current slot, then the single-touch axes. Tracking IDs are
    # left out, as the copy lifted its touches on release and a finger down
    # now stays ignored until lifted; with *lift*, slots without a touch get
    # tracking ID -1, ending touches the copy holds because the kernel
    # dropped their end.
    def abs_state(lift : Bool = false) : Array(LibInput::Event)
      codes = @caps.abs.keys
      axes = codes.reject { |code| mt?(code) }.to_h { |code| {code, abs_value(code)} }
      slots = {} of UInt16 => Array(Int32)
      lifted = [] of Int32
      slot = nil
      if (info = @caps.abs[Linux::ABS_MT_SLOT]?)
        count = info[2] + 1
        codes.each do |code|
          slots[code] = mt_values(code, count) if mt?(code) && code != Linux::ABS_MT_SLOT && code != Linux::ABS_MT_TRACKING_ID
        end
        if lift && @caps.abs.has_key?(Linux::ABS_MT_TRACKING_ID)
          mt_values(Linux::ABS_MT_TRACKING_ID, count).each_with_index { |id, index| lifted << index if id < 0 }
        end
        slot = abs_value(Linux::ABS_MT_SLOT)
      end
      Evdev.abs_events(axes, slots, slot, lifted)
    end

    # Builds the events of `#abs_state` from single-touch *axes* (code =>
    # value), per-slot *slots* (code => one value per slot), the current
    # *slot* and the *lifted* slots, which get tracking ID -1.
    def self.abs_events(axes : Hash(UInt16, Int32), slots : Hash(UInt16, Array(Int32)), slot : Int32?, lifted : Array(Int32) = [] of Int32) : Array(LibInput::Event)
      events = [] of LibInput::Event
      count = {slots.each_value.max_of?(&.size) || 0, (lifted.max? || -1) + 1}.max
      count.times do |index|
        events << event(Linux::EV_ABS, Linux::ABS_MT_SLOT, index)
        slots.each { |code, values| events << event(Linux::EV_ABS, code, values[index]) if index < values.size }
        events << event(Linux::EV_ABS, Linux::ABS_MT_TRACKING_ID, -1) if lifted.includes?(index)
      end
      events << event(Linux::EV_ABS, Linux::ABS_MT_SLOT, slot) if slot
      axes.each { |code, value| events << event(Linux::EV_ABS, code, value) }
      events << event(Linux::EV_SYN, Linux::SYN_REPORT, 0)
      events
    end

    private def self.event(type : UInt16, code : UInt16, value : Int32) : LibInput::Event
      LibInput::Event.new(type: type, code: code, value: value)
    end

    private def mt?(code : UInt16) : Bool
      Linux::ABS_MT_FIRST <= code <= Linux::ABS_MT_LAST
    end

    private def abs_value(code : UInt16) : Int32
      info = LibInput::AbsInfo.new
      Linux.ioctl(fd, Linux.eviocgabs(code), pointerof(info), "EVIOCGABS")
      info.value
    end

    private def mt_values(code : UInt16, count : Int32) : Array(Int32)
      buffer = Slice(Int32).new(count + 1)
      buffer[0] = code.to_i32
      Linux.ioctl(fd, Linux.eviocgmtslots(buffer.bytesize), buffer.to_unsafe, "EVIOCGMTSLOTS")
      buffer[1, count].to_a
    end

    def grab(on : Bool) : Nil
      return if on == @grabbed
      Linux.ioctl(fd, Linux::EVIOCGRAB, on ? 1 : 0, "grab #{@caps.name}")
      @grabbed = on
    end

    # Reads the next event; raises `IO::Error` when the device disappears.
    def read : LibInput::Event
      @file.read_fully(@buffer)
      @buffer.to_unsafe.as(LibInput::Event*).value
    end

    def close : Nil
      @file.close
    rescue IO::Error
    end

    private def read_caps : Caps
      id = LibInput::Id.new
      Linux.ioctl(fd, Linux::EVIOCGID, pointerof(id), "EVIOCGID")
      types = bits(0, 0x1f)
      codes = {} of UInt16 => Array(UInt16)
      abs = {} of UInt16 => Array(Int32)
      Linux::TYPE_MAX.each do |type, max|
        next unless types.includes?(type)
        codes[type] = bits(type, max)
      end
      codes[Linux::EV_ABS]?.try &.each do |code|
        info = LibInput::AbsInfo.new
        Linux.ioctl(fd, Linux.eviocgabs(code), pointerof(info), "EVIOCGABS")
        abs[code] = [info.value, info.minimum, info.maximum, info.fuzz, info.flat, info.resolution]
      end
      props = bitmap(Linux.eviocgprop(Linux::PROP_MAX // 8 + 1), Linux::PROP_MAX, "EVIOCGPROP")
      name = string(Linux.eviocgname(256), "EVIOCGNAME")
      Caps.new(name, [id.bustype, id.vendor, id.product, id.version], codes, abs, props)
    end

    private def bits(type : Int, max : Int) : Array(UInt16)
      bitmap(Linux.eviocgbit(type, max // 8 + 1), max, "EVIOCGBIT")
    end

    private def bitmap(request : UInt64, max : Int, what : String) : Array(UInt16)
      buffer = Bytes.new(max // 8 + 1)
      Linux.ioctl(fd, request, buffer.to_unsafe, what)
      (0..max).select { |bit| buffer[bit // 8].bit(bit % 8) == 1 }.map(&.to_u16)
    end

    private def string(request : UInt64, what : String) : String
      buffer = Bytes.new(256)
      length = Linux.ioctl(fd, request, buffer.to_unsafe, what)
      String.new(buffer[0, {length, 1}.max - 1])
    end
  end
end
