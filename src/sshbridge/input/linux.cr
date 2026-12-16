# :nodoc:
#
# Kernel ABI for evdev and uinput (x86_64 / aarch64 Linux layouts).
lib LibInput
  struct TimeVal
    sec : Int64
    usec : Int64
  end

  struct Event
    time : TimeVal
    type : UInt16
    code : UInt16
    value : Int32
  end

  struct Id
    bustype : UInt16
    vendor : UInt16
    product : UInt16
    version : UInt16
  end

  struct AbsInfo
    value : Int32
    minimum : Int32
    maximum : Int32
    fuzz : Int32
    flat : Int32
    resolution : Int32
  end

  struct UinputSetup
    id : Id
    name : UInt8[80]
    ff_effects_max : UInt32
  end

  struct UinputAbsSetup
    code : UInt16
    absinfo : AbsInfo
  end

  fun ioctl(fd : Int32, request : UInt64, ...) : Int32
end

module SSHBridge::Input
  # :nodoc:
  #
  # Event types, codes and ioctl request numbers from linux/input.h and
  # linux/uinput.h.
  module Linux
    EV_SYN = 0x00_u16
    EV_KEY = 0x01_u16
    EV_REL = 0x02_u16
    EV_ABS = 0x03_u16
    EV_MSC = 0x04_u16

    # Event types forwarded to peers.
    FORWARDED = {EV_SYN, EV_KEY, EV_REL, EV_ABS, EV_MSC}
    TYPE_MAX  = {EV_KEY => 0x2ff, EV_REL => 0x0f, EV_ABS => 0x3f, EV_MSC => 0x07}

    SYN_REPORT  = 0_u16
    SYN_DROPPED = 3_u16

    KEY_A              =    30_u16
    KEY_Z              =    44_u16
    BTN_LEFT           = 0x110_u16
    BTN_TOUCH          = 0x14a_u16
    BTN_TOOL_FINGER    = 0x145_u16
    REL_X              =  0x00_u16
    REL_Y              =  0x01_u16
    ABS_X              =  0x00_u16
    ABS_Y              =  0x01_u16
    ABS_MT_SLOT        =  0x2f_u16
    ABS_MT_FIRST       =  0x2f_u16
    ABS_MT_LAST        =  0x3f_u16
    ABS_MT_TRACKING_ID =  0x39_u16
    ABS_MT_POSITION_X  =  0x35_u16
    ABS_MT_POSITION_Y  =  0x36_u16

    INPUT_PROP_DIRECT = 0x01_u16
    PROP_MAX          =     0x1f
    KEY_MAX           =    0x2ff

    EVENT_SIZE = sizeof(LibInput::Event)

    private READ  = 2_u64
    private WRITE = 1_u64

    def self.ioc(dir : UInt64, type : Char, nr : Int, size : Int) : UInt64
      (dir << 30) | (size.to_u64 << 16) | (type.ord.to_u64 << 8) | nr.to_u64
    end

    EVIOCGID      = ioc(READ, 'E', 0x02, sizeof(LibInput::Id))
    EVIOCGRAB     = ioc(WRITE, 'E', 0x90, sizeof(Int32))
    EVIOCSCLOCKID = ioc(WRITE, 'E', 0xa0, sizeof(Int32))

    def self.eviocgkey(size : Int) : UInt64
      ioc(READ, 'E', 0x18, size)
    end

    def self.eviocgname(size : Int) : UInt64
      ioc(READ, 'E', 0x06, size)
    end

    def self.eviocgphys(size : Int) : UInt64
      ioc(READ, 'E', 0x07, size)
    end

    def self.eviocgprop(size : Int) : UInt64
      ioc(READ, 'E', 0x09, size)
    end

    def self.eviocgbit(type : Int, size : Int) : UInt64
      ioc(READ, 'E', 0x20 + type, size)
    end

    # EVIOCGMTSLOTS: a u32 axis code followed by one s32 value per slot.
    def self.eviocgmtslots(size : Int) : UInt64
      ioc(READ, 'E', 0x0a, size)
    end

    def self.eviocgabs(code : Int) : UInt64
      ioc(READ, 'E', 0x40 + code, sizeof(LibInput::AbsInfo))
    end

    UI_DEV_CREATE  = ioc(0_u64, 'U', 1, 0)
    UI_DEV_DESTROY = ioc(0_u64, 'U', 2, 0)
    UI_DEV_SETUP   = ioc(WRITE, 'U', 3, sizeof(LibInput::UinputSetup))
    UI_ABS_SETUP   = ioc(WRITE, 'U', 4, sizeof(LibInput::UinputAbsSetup))
    UI_SET_EVBIT   = ioc(WRITE, 'U', 100, sizeof(Int32))
    UI_SET_PHYS    = ioc(WRITE, 'U', 108, sizeof(Pointer(UInt8)))
    UI_SET_PROPBIT = ioc(WRITE, 'U', 110, sizeof(Int32))

    # The UI_SET_*BIT request for an event type.
    def self.ui_set_bit(type : UInt16) : UInt64
      case type
      when EV_KEY then ioc(WRITE, 'U', 101, sizeof(Int32))
      when EV_REL then ioc(WRITE, 'U', 102, sizeof(Int32))
      when EV_ABS then ioc(WRITE, 'U', 103, sizeof(Int32))
      else             ioc(WRITE, 'U', 104, sizeof(Int32))
      end
    end

    # Runs an ioctl whose third argument is *arg*; raises with *what* on failure.
    def self.ioctl(fd : Int32, request : UInt64, arg, what : String) : Int32
      result = LibInput.ioctl(fd, request, arg)
      raise RuntimeError.from_errno(what) if result < 0
      result
    end
  end
end
