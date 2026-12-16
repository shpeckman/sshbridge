module SSHBridge::Input
  # :nodoc:
  #
  # Captures local input devices in the `sshbridge __input` process
  # (`Worker`) and routes them to this machine or to one peer. A single fiber
  # owns all state and handles `Message`s; device readers, links, control
  # requests and timers feed it. Routing a frame allocates nothing, so the
  # garbage collector seldom stops it.
  #
  # Keyboards and touchpads are grabbed at all times and replayed through a
  # local uinput clone while input is local: the hotkey never reaches local
  # programs, and libinput never misses a touchpad's slot changes (it does
  # not resync a device after an ungrab and then misreads touches until the
  # device is reopened). Pointers are grabbed only while input is remote.
  # Switches wait until no key, button or finger is down, at most
  # `SWITCH_DEADLINE`. Links to the configured targets stay open and reconnect
  # with backoff, so a switch only reroutes events.
  class Router
    LOCAL = "local"

    TICK            = 1.second
    SCAN            = 2.seconds
    PONG_TIMEOUT    = 3.seconds
    SWITCH_DEADLINE = 1.second
    RETRY           = 5.seconds
    RETRY_MAX       = 1.minute

    # A device's next frame is in its `Device#events`.
    record Frame, device : UInt16
    record Resync, device : UInt16, keys : Set(UInt16)
    record DeviceGone, device : UInt16
    record LinkUp, link : Link
    record LinkDown, link : Link, reason : String
    record Reconnect, peer : String
    record Request, command : String, target : String?, reply : Channel(String)
    record Deadline
    record Tick
    record Stop, done : Channel(Nil)
    alias Message = Frame | Resync | DeviceGone | LinkUp | LinkDown | Reconnect | Request | Deadline | Tick | Stop

    private class Device
      getter id : UInt16
      getter evdev : Evdev
      getter held = Set(UInt16).new
      # The frame being read; the reader refills it once the router consumed it.
      getter events = Array(LibInput::Event).new(64)
      property clone : Uinput? = nil
      # Sub-unit motion carried between scaled REL_X and REL_Y events.
      @remainder = StaticArray(Float64, 2).new(0.0)
      @consumed = Channel(Nil).new(1)

      def initialize(@id, @evdev)
      end

      def keyboard? : Bool
        @evdev.kind.keyboard?
      end

      def touchpad? : Bool
        @evdev.kind.touchpad?
      end

      # Hands `#events` back to the reader.
      def consumed : Nil
        @consumed.send(nil) unless @consumed.closed?
      end

      # Waits until the router consumed `#events`; raises `Channel::ClosedError`
      # once the device is closed.
      def wait_consumed : Nil
        @consumed.receive
      end

      # Scales relative motion by *factor*, carrying the fraction to the next
      # event so slow movements do not round away.
      def scale(code : UInt16, value : Int32, factor : Float64) : Int32
        return value if factor == 1.0 || code > Linux::REL_Y
        exact = value * factor + @remainder[code]
        moved = exact.trunc
        @remainder[code] = exact - moved
        moved.to_i
      end

      def reset_motion : Nil
        @remainder = StaticArray(Float64, 2).new(0.0)
      end

      def close : Nil
        @consumed.close
        @evdev.close
        @clone.try(&.close)
      end
    end

    PING_FRAME    = Bytes[Protocol::PING]
    RELEASE_FRAME = Bytes[Protocol::RELEASE]

    @messages = Channel(Message).new(256)
    @devices = {} of UInt16 => Device
    @ignored = Set(String).new
    @next_id = 0_u16
    @links = {} of String => Link
    @backoff = {} of String => Time::Span
    @active = LOCAL
    @pending : String? = nil
    @pending_since = Time.instant
    @waiters = [] of Channel(String)
    @swallowed = Set(UInt16).new
    @last_scan = Time.instant
    # Reused for every frame sent to a peer.
    @frame = IO::Memory.new(4096)
    @stopped = false

    # Routes input between this machine and *peers*, the paired peer names;
    # *notify* shows a desktop notification on this machine.
    def initialize(@config : Config, @peers : Array(String), &@notify : String ->)
      @hotkey = Hotkey.parse(config.hotkey)
      @targets = config.targets || peers
    end

    # Captures the devices, connects to the targets and starts routing.
    def start : Nil
      spawn ticker
      scan
      @targets.each { |peer| connect(peer) }
      log "started; hotkey #{@config.hotkey} cycles #{cycle.join(" → ")}"
      spawn do
        until @stopped
          message = @messages.receive
          begin
            handle(message)
          rescue ex
            log "#{ex.class}: #{ex.message}"
          end
        end
      end
    end

    # Closes the links and releases the devices, destroying their clones.
    def stop : Nil
      done = Channel(Nil).new(1)
      @messages.send(Stop.new(done))
      done.receive
    end

    # Answers the control *command* `status` or `switch` (to *target*, or the
    # next one in the cycle) as JSON; a switch is answered once it happens.
    def request(command : String, target : String? = nil) : String
      reply = Channel(String).new(1)
      @messages.send(Request.new(command, target, reply))
      reply.receive
    end

    private def handle(message : Message) : Nil
      case message
      in Frame      then frame(message)
      in Resync     then resync(message)
      in DeviceGone then remove(message.device)
      in LinkUp     then link_up(message.link)
      in LinkDown   then link_down(message.link, message.reason)
      in Reconnect  then connect(message.peer)
      in Request    then answer_request(message)
      in Deadline   then try_switch
      in Tick       then tick
      in Stop       then shutdown(message.done)
      end
    end

    private def shutdown(done : Channel(Nil)) : Nil
      @stopped = true
      @links.each_value(&.close)
      @links.clear
      @devices.each_value(&.close)
      @devices.clear
      log "stopped"
      done.send(nil)
    end

    private def cycle : Array(String)
      [LOCAL] + @targets
    end

    # The target after the pending or active one in `#cycle`.
    private def next_target : String
      from = @pending || @active
      cycle[((cycle.index(from) || 0) + 1) % cycle.size]
    end

    # --- input ---

    private def frame(message : Frame) : Nil
      device = @devices[message.device]? || return
      frame(device, device.events)
    ensure
      device.try(&.consumed)
    end

    private def frame(device : Device, events : Array(LibInput::Event)) : Nil
      events.each do |event|
        next unless event.type == Linux::EV_KEY
        event.value == 0 ? device.held.delete(event.code) : device.held.add(event.code)
      end
      events.reject! { |event| hotkey?(device, event) } if device.keyboard?
      route(device, events) unless events.all? { |event| event.type == Linux::EV_SYN }
      try_switch
    end

    # Replaces a device's held keys with *keys* read from the kernel after it
    # dropped events, releasing the ones that went up meanwhile.
    private def resync(message : Resync) : Nil
      device = @devices[message.device]? || return
      released = device.held - message.keys
      log "#{device.evdev.caps.name}: events dropped; #{released.size} key(s) released"
      device.held.clear
      device.held.concat(message.keys)
      @swallowed &= message.keys
      unless released.empty?
        events = released.map { |code| event(Linux::EV_KEY, code, 0) }
        events << event(Linux::EV_SYN, Linux::SYN_REPORT, 0)
        route(device, events)
      end
      sync(device, lift: true)
      try_switch
    end

    private def event(type : UInt16, code : UInt16, value : Int32) : LibInput::Event
      event = LibInput::Event.new
      event.type = type
      event.code = code
      event.value = value
      event
    end

    # Detects the hotkey and swallows its key's press, repeats and release.
    private def hotkey?(device : Device, event : LibInput::Event) : Bool
      return false unless event.type == Linux::EV_KEY
      code = event.code
      if @swallowed.includes?(code)
        @swallowed.delete(code) if event.value == 0
        return true
      end
      return false unless event.value == 1 && @hotkey.pressed?(code, device.held)
      @swallowed << code
      pend(next_target)
      true
    end

    private def route(device : Device, events : Array(LibInput::Event)) : Nil
      if @active == LOCAL
        device.clone.try(&.write(events))
      elsif (link = @links[@active]?) && link.ready?
        io = @frame
        io.clear
        time = events.last.time
        Protocol.time(io, (time.sec * 1_000_000 + time.usec).to_u64!)
        events.each do |event|
          value = event.value
          if event.type == Linux::EV_REL
            value = device.scale(event.code, value, link.scale)
            next if value == 0
          end
          Protocol.event(io, device.id, event.type, event.code, value)
        end
        drop(link, "connection stalled") unless link.send(io.to_slice)
      end
    end

    # --- switching ---

    private def pend(target : String) : Nil
      @pending = target
      @pending_since = Time.instant
      spawn do
        sleep SWITCH_DEADLINE
        @messages.send(Deadline.new)
      end
      try_switch
    end

    # Switches to the pending target once nothing is held, or anyway after
    # `SWITCH_DEADLINE`, and once its link is ready.
    private def try_switch : Nil
      target = @pending || return
      overdue = Time.instant - @pending_since >= SWITCH_DEADLINE
      return if !overdue && @devices.each_value.any? { |device| !device.held.empty? }
      unless target == LOCAL
        return unless connect(target).ready?
      end
      switch(target)
    end

    private def switch(target : String) : Nil
      @pending = nil
      unless target == @active
        if @active == LOCAL
          @devices.each_value { |device| device.clone.try(&.release) }
        else
          @links[@active]?.try(&.send(RELEASE_FRAME))
        end
        previous, @active = @active, target
        retarget
        log "input goes to #{target}"
        carry_clipboard(previous, target)
      end
      answer({active: @active}.to_json)
    end

    # Moves files copied on the machine input leaves to the one it goes to,
    # in the background.
    private def carry_clipboard(from : String, to : String) : Nil
      return unless SSHBridge::Config.load.clipboard && Clipboard.available?
      spawn do
        Clipboard.pull(from) unless from == LOCAL
        Clipboard.push(to) unless to == LOCAL
      rescue ex : Error
        log "clipboard: #{ex.message}"
      end
    rescue ex : Error
      log "clipboard: #{ex.message}"
    end

    # Points every device at the new `@active` target.
    private def retarget : Nil
      @devices.each_value do |device|
        device.reset_motion
        grab(device)
        sync(device)
      end
    end

    private def grab(device : Device) : Nil
      device.evdev.grab(!device.clone.nil? || @active != LOCAL)
    rescue ex : RuntimeError
      log "#{device.evdev.caps.name}: #{ex.message}"
    end

    # Brings the active target's copy of a touchpad (its local clone or the
    # peer's device) up to date: it missed the slot and axis changes the
    # kernel reports only once, and would put the next touches in the wrong
    # slot or see them jump. *lift* ends touches it still holds.
    private def sync(device : Device, lift : Bool = false) : Nil
      return unless device.touchpad?
      route(device, device.evdev.abs_state(lift))
    rescue ex : RuntimeError
      log "#{device.evdev.caps.name}: #{ex.message}"
    end

    private def answer(reply : String) : Nil
      @waiters.each(&.send(reply))
      @waiters.clear
    end

    # --- links ---

    private def connect(peer : String) : Link
      @links[peer] ||= Link.new(peer, @messages)
    end

    private def link_up(link : Link) : Nil
      return unless @links[link.peer]?.same?(link)
      @backoff.delete(link.peer)
      link.scale = @config.scale[link.peer]? || ratio(link.screen, Screen.width)
      @devices.each_value { |device| announce(link, device) }
      log "connected to #{link.peer} (pointer scale #{link.scale.round(2)})"
      try_switch
    end

    private def ratio(remote : Int32?, local : Int32?) : Float64
      return 1.0 unless remote && local && remote > 0 && local > 0
      remote / local
    end

    private def link_down(link : Link, reason : String) : Nil
      return unless @links[link.peer]?.same?(link)
      peer = link.peer
      @links.delete(peer)
      log "#{peer}: #{reason}" unless @backoff.has_key?(peer)
      if @active == peer
        @active = LOCAL
        retarget
        notify("Lost #{peer} (#{reason}); input is local again")
      end
      if @pending == peer
        @pending = nil
        notify("Cannot reach #{peer}: #{reason}")
        answer({error: "cannot reach #{peer}: #{reason}"}.to_json)
      end
      retry(peer) if @targets.includes?(peer)
    end

    # Reconnects *peer* after a delay that doubles per failure up to `RETRY_MAX`.
    private def retry(peer : String) : Nil
      delay = @backoff[peer]?.try { |last| {last * 2, RETRY_MAX}.min } || RETRY
      @backoff[peer] = delay
      spawn do
        sleep delay
        @messages.send(Reconnect.new(peer))
      end
    end

    private def drop(link : Link, reason : String) : Nil
      link.close
      link_down(link, reason)
    end

    private def announce(link : Link, device : Device) : Nil
      io = IO::Memory.new
      Protocol.device(io, device.id, device.evdev.caps.scaled(link.scale))
      link.send(io.to_slice)
    end

    private def tick : Nil
      now = Time.instant
      @links.values.each do |link|
        next unless link.ready?
        if now - link.last_pong > PONG_TIMEOUT
          drop(link, "no answer for #{PONG_TIMEOUT.total_seconds.to_i} s")
        elsif !link.send(PING_FRAME)
          drop(link, "connection stalled")
        end
      end
      scan if now - @last_scan >= SCAN
    end

    private def ticker : Nil
      loop do
        sleep TICK
        @messages.send(Tick.new)
      end
    end

    # --- devices ---

    private def scan : Nil
      @last_scan = Time.instant
      paths = Dir.glob("/dev/input/event*").to_set
      @ignored &= paths
      open = @devices.each_value.map(&.evdev.path).to_set
      paths.each do |path|
        next if @ignored.includes?(path) || open.includes?(path)
        evdev = (Evdev.new(path) rescue nil) || next
        if !evdev.capture?(@config.devices)
          evdev.close
          @ignored << path
        elsif (evdev.kind.keyboard? || evdev.kind.touchpad?) && evdev.keys_down?
          evdev.close # grabbing now would leave the key or touch stuck locally; retry later
        else
          add(evdev)
        end
      end
    end

    private def add(evdev : Evdev) : Nil
      @next_id &+= 1
      device = Device.new(@next_id, evdev)
      if device.keyboard? || device.touchpad?
        device.clone = begin
          Uinput.new(evdev.caps)
        rescue ex : Error | RuntimeError | File::Error
          effect = device.keyboard? ? "the hotkey also reaches local programs" : "it may misread touches after switching back"
          log "#{evdev.caps.name}: no local clone (#{ex.message}); #{effect}"
          nil
        end
      end
      @devices[device.id] = device
      grab(device)
      @links.each_value { |link| announce(link, device) if link.ready? }
      sync(device)
      spawn read(device)
      log "captured #{evdev.caps.name} (#{evdev.kind.to_s.downcase}, #{evdev.path})"
    end

    private def remove(id : UInt16) : Nil
      device = @devices.delete(id) || return
      device.close
      io = IO::Memory.new
      Protocol.remove(io, id)
      @links.each_value { |link| link.send(io.to_slice) if link.ready? }
      @ignored.delete(device.evdev.path)
      log "released #{device.evdev.caps.name}"
      try_switch
    end

    # Reads frames into `Device#events` until the device disappears or is
    # closed, waiting after each until the router consumed it. After
    # `SYN_DROPPED` the kernel discards events up to the next `SYN_REPORT`;
    # the key state is then read back with `Evdev#keys`.
    private def read(device : Device) : Nil
      events = device.events
      dropped = false
      loop do
        event = device.evdev.read
        if event.type == Linux::EV_SYN
          if event.code == Linux::SYN_DROPPED
            events.clear
            dropped = true
          elsif event.code == Linux::SYN_REPORT
            if dropped
              dropped = false
              events.clear
              @messages.send(Resync.new(device.id, device.evdev.keys))
            else
              events << event
              @messages.send(Frame.new(device.id))
              device.wait_consumed
              events.clear
            end
          end
        elsif !dropped && Linux::FORWARDED.includes?(event.type)
          events << event
        end
      end
    rescue IO::Error | RuntimeError | Channel::ClosedError
      @messages.send(DeviceGone.new(device.id)) unless @stopped
    end

    # --- control ---

    private def answer_request(message : Request) : Nil
      reply = case message.command
              when "status" then status.to_json
              when "switch" then switch_request(message.target, message.reply)
              else               {error: "unknown request"}.to_json
              end
      message.reply.send(reply) if reply
    end

    # Switches to *target*, or to the next target in `#cycle` when nil.
    private def switch_request(target : String?, reply : Channel(String)) : String?
      target ||= next_target
      unless target == LOCAL || @targets.includes?(target) || @peers.includes?(target)
        return {error: "unknown target '#{target}'; targets: #{cycle.join(", ")}"}.to_json
      end
      return {active: @active}.to_json if target == @active && @pending.nil?
      @waiters << reply
      pend(target)
      nil
    rescue ex : Error
      {error: ex.message}.to_json
    end

    private def status
      {
        active:  @active,
        pending: @pending,
        hotkey:  @config.hotkey,
        targets: cycle,
        devices: @devices.values.map { |device|
          {name: device.evdev.caps.name, kind: device.evdev.kind.to_s.downcase, path: device.evdev.path}
        },
        links: @links.values.map { |link|
          {peer: link.peer, state: link.state.to_s.downcase, scale: link.scale.round(2)}
        },
      }
    end

    # --- output ---

    private def log(message : String) : Nil
      Log.info { "input: #{message}" }
    end

    private def notify(message : String) : Nil
      log message
      @notify.call(message)
    end
  end
end
