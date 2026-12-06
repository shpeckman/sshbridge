require "socket"

module SSHBridge::Input
  # :nodoc:
  #
  # Watches sides of this machine's desktop for the pointer and places the
  # cursor on a side, so input can switch by crossing a screen edge.
  #
  # A watched side gets a transparent strip one logical pixel wide on every
  # output touching it: a wlr-layer-shell overlay surface (KDE Plasma and
  # wlroots compositors), whose pointer enter event marks the crossing.
  # Positions run 0..`FULL` along a side of the desktop's bounding box.
  # `#move` writes to an absolute uinput pointer, which KWin maps onto the
  # whole desktop. A minimal Wayland client speaks the wire protocol itself
  # and reconnects every `RETRY` while the compositor is gone.
  class Edge
    enum Side
      Left
      Right
      Top
      Bottom

      def opposite : Side
        case self
        in Left   then Right
        in Right  then Left
        in Top    then Bottom
        in Bottom then Top
        end
      end

      def vertical? : Bool
        left? || right?
      end
    end

    FULL   = 65535
    RETRY  = 5.seconds
    SETTLE = 300.milliseconds # enters this soon after a strip appears come from a cursor already there
    INSET  = 2                # logical pixels between a side and the cursor `#move` places

    # udev only types an absolute device as a mouse when it has a button.
    POINTER = Caps.new("sshbridge pointer", [0x06_u16, 0_u16, 0_u16, 1_u16],
      {Linux::EV_KEY => [Linux::BTN_LEFT], Linux::EV_ABS => [Linux::ABS_X, Linux::ABS_Y]},
      {Linux::ABS_X => [0, 0, FULL, 0, 0, 0], Linux::ABS_Y => [0, 0, FULL, 0, 0, 0]},
      [] of UInt16)

    record Box, x : Int32, y : Int32, width : Int32, height : Int32 do
      def right : Int32
        x + width
      end

      def bottom : Int32
        y + height
      end
    end

    @sides = Set(Side).new
    @session : Session? = nil
    @parked : {Side, Int32}? = nil
    @closed = false

    # Calls *entered* with the side and position when the pointer enters a
    # watched side, and *report* with changes of the connection's state.
    def initialize(@entered : Side, Int32 ->, @report : (String ->)? = nil)
      @pointer = Uinput.new(POINTER)
      spawn run
    end

    # Returns the compositor's socket path, or nil without a Wayland session.
    def self.socket : String?
      dir = ENV["XDG_RUNTIME_DIR"]? || "/run/user/#{LibC.getuid}"
      if display = ENV["WAYLAND_DISPLAY"]?
        path = display.starts_with?('/') ? display : File.join(dir, display)
        return File.exists?(path) ? path : nil
      end
      Dir.glob(File.join(dir, "wayland-*")).reject(&.ends_with?(".lock")).sort.first?
    end

    # Returns why screen edges cannot work here, or nil when they can.
    def self.problem : String?
      path = socket || return "no Wayland session"
      session = Session.new(path, ->(_side : Side, _position : Int32) { })
      begin
        session.run(until_synced: true)
        nil
      ensure
        session.close
      end
    rescue ex : Error | IO::Error | Socket::Error
      ex.message
    end

    # Watches exactly *sides* from now on.
    def watch(sides : Enumerable(Side)) : Nil
      @sides = sides.to_set
      @session.try &.watch(@sides)
    end

    # Places the cursor `INSET` pixels inside *side* at *position*, once the
    # desktop's outputs are known.
    def move(side : Side, position : Int32) : Nil
      unless box = @session.try(&.desktop)
        @parked = {side, position}
        return
      end
      @parked = nil
      along = position.clamp(0, FULL) / FULL
      x, y = case side
             in .left?   then {box.x + INSET, box.y + along * (box.height - 1)}
             in .right?  then {box.right - 1 - INSET, box.y + along * (box.height - 1)}
             in .top?    then {box.x + along * (box.width - 1), box.y + INSET}
             in .bottom? then {box.x + along * (box.width - 1), box.bottom - 1 - INSET}
             end
      place(scale(x - box.x, box.width), scale(y - box.y, box.height))
    end

    def close : Nil
      @closed = true
      @session.try &.close
      @pointer.close
    end

    private def scale(offset : Number, length : Int32) : Int32
      ((offset + 0.5) / length * FULL).round.to_i.clamp(0, FULL)
    end

    # The kernel drops absolute values equal to the last one, so each move
    # first goes one step off.
    private def place(x : Int32, y : Int32) : Nil
      {x == 0 ? 1 : x - 1, x}.zip({y == 0 ? 1 : y - 1, y}) do |ax, ay|
        @pointer.write(Linux::EV_ABS, Linux::ABS_X, ax)
        @pointer.write(Linux::EV_ABS, Linux::ABS_Y, ay)
        @pointer.write(Linux::EV_SYN, Linux::SYN_REPORT, 0)
      end
    end

    private def run : Nil
      failure = nil
      until @closed
        reason = connect
        @report.try &.call("screen edges off: #{reason}") unless reason == failure || @closed
        failure = reason
        sleep RETRY unless @closed
      end
    end

    private def unpark : Nil
      @parked.try { |side, position| move(side, position) }
    end

    private def connect : String
      path = Edge.socket || return "no Wayland session"
      session = Session.new(path, @entered, ->unpark)
      @session = session
      session.watch(@sides)
      session.run(until_synced: true)
      @report.try &.call("watching screen edges")
      session.run
      "the compositor closed the connection"
    rescue ex : Error | IO::Error | Socket::Error
      ex.message.to_s
    ensure
      @session = nil
      session.try &.close
    end

    # One connection to the compositor.
    private class Session
      enum Kind
        Display
        Registry
        Callback
        Compositor
        Seat
        Pointer
        Output
        Outputs
        XdgOutput
        LayerShell
        LayerSurface
        Surface
        Viewporter
        Viewport
        Pixels
        Buffer
      end

      GLOBALS = {
        "wl_compositor"                     => {Kind::Compositor, 4_u32},
        "wl_seat"                           => {Kind::Seat, 5_u32},
        "wl_output"                         => {Kind::Output, 1_u32},
        "zxdg_output_manager_v1"            => {Kind::Outputs, 2_u32},
        "zwlr_layer_shell_v1"               => {Kind::LayerShell, 1_u32},
        "wp_viewporter"                     => {Kind::Viewporter, 1_u32},
        "wp_single_pixel_buffer_manager_v1" => {Kind::Pixels, 1_u32},
      }
      FORMAT       = IO::ByteFormat::SystemEndian
      DISPLAY      = 1_u32
      OVERLAY      = 3_u32
      POINTER_SEAT = 1_u32
      ANCHORS      = {Side::Left => 7_u32, Side::Right => 11_u32, Side::Top => 13_u32, Side::Bottom => 14_u32}

      private class Output
        getter id : UInt32
        property xdg : UInt32? = nil
        property x = 0
        property y = 0
        property width = 0
        property height = 0
        property? ready = false

        def initialize(@id : UInt32)
        end

        def box : Box
          Box.new(x, y, width, height)
        end
      end

      private class Strip
        getter side : Side
        getter output : Output
        getter surface : UInt32
        getter viewport : UInt32
        getter layer : UInt32
        property shown : Time::Instant? = nil

        def initialize(@side, @output, @surface, @viewport, @layer)
        end
      end

      @next = 2_u32
      @objects = {DISPLAY => Kind::Display}
      @globals = {} of Kind => UInt32
      @outputs = {} of UInt32 => Output
      @strips = [] of Strip
      @sides = Set(Side).new
      @registry = 0_u32
      @synced = false
      @out = IO::Memory.new
      @lock = Mutex.new

      def initialize(path : String, @entered : Side, Int32 ->, @ready : -> Nil = -> { })
        @socket = UNIXSocket.new(path)
        @registry = create(Kind::Registry)
        request(DISPLAY, 1, @registry)
        request(DISPLAY, 0, create(Kind::Callback))
        flush
      end

      # Reads events until the connection ends, or with *until_synced* until
      # the first round trip finished and the globals are bound.
      def run(until_synced : Bool = false) : Nil
        header = Bytes.new(8)
        until until_synced && @synced
          @socket.read_fully?(header) || return
          object = FORMAT.decode(UInt32, header[0, 4])
          word = FORMAT.decode(UInt32, header[4, 4])
          body = Bytes.new((word >> 16) - 8)
          @socket.read_fully(body)
          event(object, (word & 0xffff).to_i, IO::Memory.new(body))
          flush
        end
      end

      def watch(sides : Set(Side)) : Nil
        @sides = sides
        reconcile
        flush
      end

      # Returns the bounding box of every known output, or nil.
      def desktop : Box?
        boxes = @outputs.each_value.select(&.ready?).map(&.box).to_a
        return if boxes.empty?
        left, top = boxes.min_of(&.x), boxes.min_of(&.y)
        Box.new(left, top, boxes.max_of(&.right) - left, boxes.max_of(&.bottom) - top)
      end

      def close : Nil
        @socket.close
      rescue IO::Error
      end

      private def event(object : UInt32, opcode : Int32, args : IO) : Nil
        case {@objects[object]?, opcode}
        when {Kind::Display, 0}
          uint(args)
          uint(args)
          raise Error.new("compositor error: #{string(args)}")
        when {Kind::Registry, 0}     then global(uint(args), string(args), uint(args))
        when {Kind::Registry, 1}     then removed(uint(args))
        when {Kind::Callback, 0}     then synced(object)
        when {Kind::Seat, 0}         then capabilities(uint(args))
        when {Kind::Pointer, 0}      then uint(args); entered(uint(args), int(args), int(args))
        when {Kind::XdgOutput, 0}    then xdg(object).try { |output| output.x, output.y = int(args), int(args) }
        when {Kind::XdgOutput, 1}    then xdg(object).try { |output| output.width, output.height = int(args), int(args) }
        when {Kind::XdgOutput, 2}    then xdg(object).try { |output| output.ready = true; reconcile; @ready.call }
        when {Kind::LayerSurface, 0} then configure(object, uint(args), uint(args), uint(args))
        when {Kind::LayerSurface, 1} then @strips.find(&.layer.== object).try { |strip| destroy(strip) }
        end
      end

      private def global(name : UInt32, interface : String, version : UInt32) : Nil
        kind, wanted = GLOBALS[interface]? || return
        if kind.output?
          output = Output.new(bind(name, interface, Math.min(version, wanted), kind))
          @outputs[name] = output
          describe(output)
        elsif !@globals.has_key?(kind)
          @globals[kind] = bind(name, interface, Math.min(version, wanted), kind)
          @outputs.each_value { |output| describe(output) } if kind.outputs?
        end
      end

      private def bind(name : UInt32, interface : String, version : UInt32, kind : Kind) : UInt32
        id = create(kind)
        request(@registry, 0, name, interface, version, id)
        id
      end

      private def describe(output : Output) : Nil
        manager = @globals[Kind::Outputs]? || return
        return if output.xdg
        id = create(Kind::XdgOutput)
        output.xdg = id
        request(manager, 1, id, output.id)
      end

      private def xdg(object : UInt32) : Output?
        @outputs.each_value.find(&.xdg.== object)
      end

      private def removed(name : UInt32) : Nil
        output = @outputs.delete(name) || return
        @strips.select(&.output.same?(output)).each { |strip| destroy(strip) }
        output.xdg.try { |id| request(id, 0); @objects.delete(id) }
        reconcile
      end

      private def synced(callback : UInt32) : Nil
        @objects.delete(callback)
        return if @synced
        unless @globals.has_key?(Kind::LayerShell)
          raise Error.new("the compositor has no wlr-layer-shell; screen edges need KDE Plasma or a wlroots desktop")
        end
        missing = GLOBALS.compact_map { |interface, (kind, _)| interface unless kind.output? || @globals.has_key?(kind) }
        raise Error.new("the compositor lacks #{missing.join(", ")}") unless missing.empty?
        pixels = create(Kind::Buffer)
        @globals[Kind::Buffer] = pixels
        request(@globals[Kind::Pixels], 1, pixels, 0_u32, 0_u32, 0_u32, 0_u32)
        @synced = true
        reconcile
      end

      private def capabilities(caps : UInt32) : Nil
        return if caps & POINTER_SEAT == 0 || @globals.has_key?(Kind::Pointer)
        pointer = create(Kind::Pointer)
        @globals[Kind::Pointer] = pointer
        request(@globals[Kind::Seat], 0, pointer)
      end

      private def entered(surface : UInt32, sx : Int32, sy : Int32) : Nil
        strip = @strips.find(&.surface.== surface) || return
        shown = strip.shown || return
        return if Time.instant - shown < SETTLE
        box = desktop || return
        output = strip.output
        position = if strip.side.vertical?
                     (output.y + sy / 256 - box.y) / Math.max(box.height - 1, 1)
                   else
                     (output.x + sx / 256 - box.x) / Math.max(box.width - 1, 1)
                   end
        @entered.call(strip.side, (position * FULL).round.to_i.clamp(0, FULL))
      end

      private def configure(layer : UInt32, serial : UInt32, width : UInt32, height : UInt32) : Nil
        strip = @strips.find(&.layer.== layer) || return
        request(layer, 6, serial)
        vertical = strip.side.vertical?
        width = vertical ? 1 : strip.output.width if width == 0
        height = vertical ? strip.output.height : 1 if height == 0
        request(strip.surface, 1, @globals[Kind::Buffer], 0, 0)
        request(strip.viewport, 2, width.to_i32, height.to_i32)
        request(strip.surface, 6)
        strip.shown ||= Time.instant
      end

      private def reconcile : Nil
        return unless @synced
        wanted = [] of {Output, Side}
        if box = desktop
          @outputs.each_value.select(&.ready?).each do |output|
            @sides.each { |side| wanted << {output, side} if touches?(output.box, side, box) }
          end
        end
        @strips.reject { |strip| wanted.includes?({strip.output, strip.side}) }.each { |strip| destroy(strip) }
        wanted.each do |output, side|
          show(output, side) unless @strips.any? { |strip| strip.output.same?(output) && strip.side == side }
        end
      end

      private def touches?(output : Box, side : Side, desktop : Box) : Bool
        case side
        in .left?   then output.x == desktop.x
        in .right?  then output.right == desktop.right
        in .top?    then output.y == desktop.y
        in .bottom? then output.bottom == desktop.bottom
        end
      end

      private def show(output : Output, side : Side) : Nil
        surface = create(Kind::Surface)
        request(@globals[Kind::Compositor], 0, surface)
        viewport = create(Kind::Viewport)
        request(@globals[Kind::Viewporter], 1, viewport, surface)
        layer = create(Kind::LayerSurface)
        request(@globals[Kind::LayerShell], 0, layer, surface, output.id, OVERLAY, "sshbridge")
        side.vertical? ? request(layer, 0, 1_u32, 0_u32) : request(layer, 0, 0_u32, 1_u32)
        request(layer, 1, ANCHORS[side])
        request(layer, 2, -1)
        request(surface, 6)
        @strips << Strip.new(side, output, surface, viewport, layer)
      end

      private def destroy(strip : Strip) : Nil
        @strips.delete(strip)
        request(strip.layer, 7)
        request(strip.viewport, 0)
        request(strip.surface, 0)
        {strip.layer, strip.viewport, strip.surface}.each { |id| @objects.delete(id) }
      end

      private def create(kind : Kind) : UInt32
        id = @next
        @next += 1
        @objects[id] = kind
        id
      end

      private def request(object : UInt32, opcode : Int32, *args) : Nil
        body = IO::Memory.new
        args.each { |arg| put(body, arg) }
        @out.write_bytes(object, FORMAT)
        @out.write_bytes((8 + body.size).to_u32 << 16 | opcode.to_u32, FORMAT)
        @out.write(body.to_slice)
      end

      private def put(io : IO, arg : UInt32 | Int32) : Nil
        io.write_bytes(arg, FORMAT)
      end

      private def put(io : IO, arg : String) : Nil
        size = arg.bytesize + 1
        io.write_bytes(size.to_u32, FORMAT)
        io << arg
        (size + (-size % 4)).-(arg.bytesize).times { io.write_byte(0) }
      end

      private def uint(io : IO) : UInt32
        io.read_bytes(UInt32, FORMAT)
      end

      private def int(io : IO) : Int32
        io.read_bytes(Int32, FORMAT)
      end

      private def string(io : IO) : String
        size = uint(io).to_i
        return "" if size == 0
        text = io.read_string(size - 1)
        io.skip(1 + (-size % 4))
        text
      end

      # Sends the queued requests; the queue is taken first so requests
      # queued by another fiber during the write go out with the next flush.
      private def flush : Nil
        return if @out.empty?
        data = @out.to_slice.dup
        @out.clear
        @lock.synchronize { @socket.write(data) }
      end
    end
  end
end
