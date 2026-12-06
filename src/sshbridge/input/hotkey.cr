module SSHBridge::Input
  # :nodoc:
  #
  # A key combination such as `ctrl+alt+space`: modifiers, then one key.
  struct Hotkey
    MODIFIERS = {
      "ctrl"  => {29_u16, 97_u16},
      "alt"   => {56_u16, 100_u16},
      "shift" => {42_u16, 54_u16},
      "super" => {125_u16, 126_u16},
    }

    KEYS = begin
      keys = {
        "esc" => 1, "escape" => 1, "backspace" => 14, "tab" => 15, "enter" => 28,
        "space" => 57, "grave" => 41, "minus" => 12, "equal" => 13,
        "leftbrace" => 26, "rightbrace" => 27, "semicolon" => 39, "apostrophe" => 40,
        "backslash" => 43, "comma" => 51, "dot" => 52, "slash" => 53,
        "capslock" => 58, "scrolllock" => 70, "pause" => 119, "insert" => 110,
        "delete" => 111, "home" => 102, "end" => 107, "pageup" => 104, "pagedown" => 109,
        "up" => 103, "down" => 108, "left" => 105, "right" => 106,
        "f11" => 87, "f12" => 88,
      }
      {"1234567890" => 2, "qwertyuiop" => 16, "asdfghjkl" => 30, "zxcvbnm" => 44}.each do |row, first|
        row.each_char_with_index { |char, index| keys[char.to_s] = first + index }
      end
      (1..10).each { |number| keys["f#{number}"] = 58 + number }
      keys.transform_values(&.to_u16)
    end

    getter modifiers : Array(Tuple(UInt16, UInt16))
    getter key : UInt16

    def initialize(@modifiers, @key)
    end

    def self.parse(text : String) : Hotkey
      parts = text.downcase.split('+').map(&.strip)
      key = KEYS[parts.pop]? || raise Error.new("hotkey '#{text}': last part must be a key (#{KEYS.keys.first(8).join(", ")}, ...)")
      modifiers = parts.map do |part|
        MODIFIERS[part]? || raise Error.new("hotkey '#{text}': unknown modifier '#{part}' (#{MODIFIERS.keys.join(", ")})")
      end
      raise Error.new("hotkey '#{text}': needs at least one modifier") if modifiers.empty?
      new(modifiers, key)
    end

    # Whether pressing *code* while *held* keys are down completes the hotkey.
    def pressed?(code : UInt16, held : Set(UInt16)) : Bool
      code == @key && @modifiers.all? { |left, right| held.includes?(left) || held.includes?(right) }
    end
  end
end
