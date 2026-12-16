module SSHBridge::Input
  # :nodoc:
  #
  # A virtual input device created through /dev/uinput from a peer's `Caps`.
  # Tracks held keys and touch slots so `#release` can return it to rest.
  class Uinput
    PATH                  = "/dev/uinput"
    private RELEASE_GRACE = 50.milliseconds

    @held = Set(UInt16).new
    @touches = Set(Int32).new
    @slot = 0

    def initialize(caps : Caps)
      @file = Uinput.open
      begin
        setup(caps)
      rescue ex
        @file.close
        raise ex
      end
    end

    protected def self.open : File
      file = File.new(PATH, "r+")
      file.sync = true
      file
    rescue File::AccessDeniedError
      raise Error.new("cannot open #{PATH} (permission denied); run: sshbridge enable --input")
    end

    # Writes one event; the kernel stamps it with *time* (CLOCK_MONOTONIC,
    # Linux 6.5 or later) or, when zero, with the moment of writing.
    def write(type : UInt16, code : UInt16, value : Int32, time = LibInput::TimeVal.new) : Nil
      track(type, code, value)
      event = LibInput::Event.new(time: time, type: type, code: code, value: value)
      @file.write(Slice.new(pointerof(event).as(UInt8*), Linux::EVENT_SIZE))
    end

    # Writes *events* with one system call, each stamped like `#write` stamps
    # its *time*.
    def write(events : Array(LibInput::Event)) : Nil
      return if events.empty?
      events.each { |event| track(event.type, event.code, event.value) }
      @file.write(Slice.new(events.to_unsafe.as(UInt8*), events.size * Linux::EVENT_SIZE))
    end

    # Lifts every touch and releases every held key and button. Returns
    # whether anything was held.
    def release : Bool
      return false if @held.empty? && @touches.empty?
      slot_before = @slot
      @touches.dup.each do |slot|
        write(Linux::EV_ABS, Linux::ABS_MT_SLOT, slot)
        write(Linux::EV_ABS, Linux::ABS_MT_TRACKING_ID, -1)
      end
      @held.dup.each { |code| write(Linux::EV_KEY, code, 0) }
      write(Linux::EV_ABS, Linux::ABS_MT_SLOT, slot_before) if @slot != slot_before
      write(Linux::EV_SYN, Linux::SYN_REPORT, 0)
      true
    end

    # Releases what is held, then destroys the device.
    def close : Nil
      # Readers get ENODEV before any queued event once the device is gone,
      # so give them time to read the releases. libinput otherwise keeps a
      # key held on the touchpad's disable-while-typing and ignores touches.
      sleep RELEASE_GRACE if release
      LibInput.ioctl(@file.fd, Linux::UI_DEV_DESTROY)
      @file.close
    rescue IO::Error
    end

    private def track(type : UInt16, code : UInt16, value : Int32) : Nil
      case type
      when Linux::EV_KEY
        value == 0 ? @held.delete(code) : @held.add(code)
      when Linux::EV_ABS
        case code
        when Linux::ABS_MT_SLOT        then @slot = value
        when Linux::ABS_MT_TRACKING_ID then value < 0 ? @touches.delete(@slot) : @touches.add(@slot)
        end
      end
    end

    private def setup(caps : Caps) : Nil
      fd = @file.fd
      caps.codes.each do |type, codes|
        Linux.ioctl(fd, Linux::UI_SET_EVBIT, type.to_i32, "UI_SET_EVBIT")
        next if type == Linux::EV_ABS
        request = Linux.ui_set_bit(type)
        codes.each { |code| Linux.ioctl(fd, request, code.to_i32, "UI_SET_*BIT") }
      end
      caps.abs.each do |code, info|
        Linux.ioctl(fd, Linux.ui_set_bit(Linux::EV_ABS), code.to_i32, "UI_SET_ABSBIT")
        absinfo = LibInput::AbsInfo.new(value: info[0], minimum: info[1], maximum: info[2],
          fuzz: info[3], flat: info[4], resolution: info[5])
        abs_setup = LibInput::UinputAbsSetup.new(code: code, absinfo: absinfo)
        Linux.ioctl(fd, Linux::UI_ABS_SETUP, pointerof(abs_setup), "UI_ABS_SETUP")
      end
      caps.props.each { |prop| Linux.ioctl(fd, Linux::UI_SET_PROPBIT, prop.to_i32, "UI_SET_PROPBIT") }
      Linux.ioctl(fd, Linux::UI_SET_PHYS, Evdev::PHYS.to_unsafe, "UI_SET_PHYS")
      setup = LibInput::UinputSetup.new
      setup.id = LibInput::Id.new(bustype: caps.id[0], vendor: caps.id[1], product: caps.id[2], version: caps.id[3])
      name = caps.name.to_slice[0, {caps.name.bytesize, 79}.min]
      name.copy_to(pointerof(setup.@name).as(UInt8*), name.size)
      Linux.ioctl(fd, Linux::UI_DEV_SETUP, pointerof(setup), "UI_DEV_SETUP")
      Linux.ioctl(fd, Linux::UI_DEV_CREATE, 0, "UI_DEV_CREATE")
    end
  end
end
