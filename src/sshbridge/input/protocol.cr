module SSHBridge::Input
  # :nodoc:
  #
  # Byte stream from the capturing machine to `sshbridge input-sink` on a peer.
  # Each frame starts with a kind byte; integers are little-endian.
  #
  #   'D' id:u16 size:u32 json   create device *id* from `Caps` JSON
  #   'R' id:u16                 remove device *id*
  #   'T' usec:u64               capture time of the next events (0: unknown)
  #   'E' id:u16 type:u16 code:u16 value:i32
  #   'U'                        release every held key, button and touch
  #   'P'                        ping; the sink answers with one 'p' byte
  #   'W' side:u8                screen edges are in use; *side* (`Edge::Side`)
  #                              of the sink's desktop faces the sender
  #   'A' position:i32           input arrives through that side: watch it and
  #                              place the cursor at *position* (0..`Edge::FULL`)
  #                              unless negative; 'U' ends the watch
  #
  # The sink starts by printing `READY`, a space, its screen width in logical
  # pixels (0 when unknown) and a newline once its terminal is in raw mode,
  # then sends only these frames:
  #
  #   'p'                        pong
  #   'L' position:u16           the pointer left through the watched side
  module Protocol
    VERSION = 5
    NAME    = "sshbridge-input-sink"
    READY   = "#{NAME} #{VERSION}"

    DEVICE  = 'D'.ord.to_u8
    REMOVE  = 'R'.ord.to_u8
    TIME    = 'T'.ord.to_u8
    EVENT   = 'E'.ord.to_u8
    RELEASE = 'U'.ord.to_u8
    PING    = 'P'.ord.to_u8
    PONG    = 'p'.ord.to_u8
    EDGE    = 'W'.ord.to_u8
    ARRIVE  = 'A'.ord.to_u8
    LEAVE   = 'L'.ord.to_u8

    FORMAT = IO::ByteFormat::LittleEndian

    def self.device(io : IO, id : UInt16, caps : Caps) : Nil
      json = caps.to_json
      io.write_byte(DEVICE)
      io.write_bytes(id, FORMAT)
      io.write_bytes(json.bytesize.to_u32, FORMAT)
      io << json
    end

    def self.remove(io : IO, id : UInt16) : Nil
      io.write_byte(REMOVE)
      io.write_bytes(id, FORMAT)
    end

    def self.time(io : IO, usec : UInt64) : Nil
      io.write_byte(TIME)
      io.write_bytes(usec, FORMAT)
    end

    def self.edge(io : IO, side : Edge::Side) : Nil
      io.write_byte(EDGE)
      io.write_byte(side.value.to_u8)
    end

    def self.arrive(io : IO, position : Int32) : Nil
      io.write_byte(ARRIVE)
      io.write_bytes(position, FORMAT)
    end

    def self.leave(io : IO, position : Int32) : Nil
      io.write_byte(LEAVE)
      io.write_bytes(position.clamp(0, Edge::FULL).to_u16, FORMAT)
    end

    def self.event(io : IO, id : UInt16, type : UInt16, code : UInt16, value : Int32) : Nil
      io.write_byte(EVENT)
      io.write_bytes(id, FORMAT)
      io.write_bytes(type, FORMAT)
      io.write_bytes(code, FORMAT)
      io.write_bytes(value, FORMAT)
    end
  end
end
