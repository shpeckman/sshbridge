require "json"

module SSHBridge::Input
  # :nodoc:
  #
  # What an input device can emit, enough to recreate it with uinput.
  struct Caps
    include JSON::Serializable

    enum Kind
      Keyboard
      Pointer
      Touchpad
    end

    getter name : String
    getter id : Array(UInt16) # bustype, vendor, product, version
    getter codes : Hash(UInt16, Array(UInt16))
    getter abs : Hash(UInt16, Array(Int32)) # code => value, minimum, maximum, fuzz, flat, resolution
    getter props : Array(UInt16)

    # Touchpad axes whose resolution `#scaled` changes.
    SCALED_AXES = {Linux::ABS_X, Linux::ABS_Y, Linux::ABS_MT_POSITION_X, Linux::ABS_MT_POSITION_Y}

    def initialize(@name, @id, @codes, @abs, @props)
    end

    # A touchpad copy whose resolution (units per mm) is divided by *factor*,
    # so the receiving libinput moves the pointer *factor* times as far while
    # coordinates, taps and gestures stay untouched. Other devices: `self`.
    def scaled(factor : Float64) : Caps
      return self if factor == 1.0 || !kind.try(&.touchpad?)
      abs = @abs.to_h do |code, info|
        next {code, info} unless SCALED_AXES.includes?(code) && info[5] > 0
        scaled = info.dup
        scaled[5] = {(info[5] / factor).round.to_i, 1}.max
        {code, scaled}
      end
      Caps.new(@name, @id, @codes, abs, @props)
    end

    def has?(type : UInt16, code : Int) : Bool
      @codes[type]?.try(&.includes?(code.to_u16)) || false
    end

    # The device class sshbridge captures it as, or nil for other devices
    # (power buttons, lid switches, headsets, touchscreens, ...).
    def kind : Kind?
      return if @props.includes?(Linux::INPUT_PROP_DIRECT)
      key = Linux::EV_KEY
      if has?(key, Linux::BTN_TOUCH) && has?(key, Linux::BTN_TOOL_FINGER) &&
         (has?(Linux::EV_ABS, Linux::ABS_MT_POSITION_X) || has?(Linux::EV_ABS, Linux::ABS_X))
        Kind::Touchpad
      elsif has?(Linux::EV_REL, Linux::REL_X) && has?(Linux::EV_REL, Linux::REL_Y) && has?(key, Linux::BTN_LEFT)
        Kind::Pointer
      elsif (Linux::KEY_A..Linux::KEY_Z).all? { |code| has?(key, code) }
        Kind::Keyboard
      end
    end
  end
end
