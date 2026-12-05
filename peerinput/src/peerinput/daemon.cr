module PeerInput
  # :nodoc:
  #
  # `peerinput daemon`: captures local input devices and routes them to this
  # machine or to one peer. A single fiber owns all state and handles
  # `Message`s; device readers, links, the control socket and a ticker feed it.
  #
  # Keyboards are grabbed at all times and replayed through a local uinput
  # clone while input is local, so the hotkey never reaches local programs.
  # Pointers and touchpads are grabbed only while input is remote. Switches
  # wait until no key, button or finger is down.
  class Daemon
    LOCAL = "local"

    TICK         = 1.second
    SCAN         = 2.seconds
    PONG_TIMEOUT = 3.seconds
    IDLE         = 10.minutes

    record Frame, device : UInt16, events : Array(LibInput::Event)
    record DeviceGone, device : UInt16
    record LinkUp, link : Link
    record LinkDown, link : Link, reason : String
    record Request, data : JSON::Any, reply : Channel(String)
    record Tick
    alias Message = Frame | DeviceGone | LinkUp | LinkDown | Request | Tick

    private class Device
      getter id : UInt16
      getter evdev : Evdev
      getter held = Set(UInt16).new
      property clone : Uinput? = nil

      def initialize(@id, @evdev)
      end

      def keyboard? : Bool
        @evdev.kind.keyboard?
      end

      def close : Nil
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
    @active = LOCAL
    @pending : String? = nil
    @waiters = [] of Channel(String)
    @last_scan = Time.instant

    def initialize(@config : Config)
      @hotkey = Hotkey.parse(config.hotkey)
      @targets = config.target_names
    end

    def run : NoReturn
      server = Control::Server.new(Paths.socket) do |data|
        reply = Channel(String).new(1)
        @messages.send(Request.new(data, reply))
        reply.receive
      end
      spawn server.run
      spawn ticker
      scan
      log "started; hotkey #{@config.hotkey} cycles #{cycle.join(" → ")}"
      loop { handle(@messages.receive) }
    end

    private def handle(message : Message) : Nil
      case message
      in Frame      then frame(message)
      in DeviceGone then remove(message.device)
      in LinkUp     then link_up(message.link)
      in LinkDown   then link_down(message.link, message.reason)
      in Request    then request(message)
      in Tick       then tick
      end
    end

    private def cycle : Array(String)
      [LOCAL] + @targets
    end

    # --- input ---

    private def frame(message : Frame) : Nil
      device = @devices[message.device]? || return
      events = message.events
      events.each do |event|
        next unless event.type == Linux::EV_KEY
        event.value == 0 ? device.held.delete(event.code) : device.held.add(event.code)
      end
      events.reject! { |event| hotkey?(device, event) } if device.keyboard?
      route(device, events) unless events.all? { |event| event.type == Linux::EV_SYN }
      try_switch
    end

    @swallowed = Set(UInt16).new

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
      from = @pending || @active
      @pending = cycle[((cycle.index(from) || 0) + 1) % cycle.size]
      true
    end

    private def route(device : Device, events : Array(LibInput::Event)) : Nil
      if @active == LOCAL
        device.clone.try { |clone| events.each { |event| clone.write(event.type, event.code, event.value) } }
      elsif (link = @links[@active]?) && link.ready?
        io = IO::Memory.new(events.size * 11)
        events.each { |event| Protocol.event(io, device.id, event.type, event.code, event.value) }
        drop(link, "connection stalled") unless link.send(io.to_slice)
      end
    end

    # --- switching ---

    private def try_switch : Nil
      target = @pending || return
      return if @devices.each_value.any? { |device| !device.held.empty? }
      unless target == LOCAL
        link = @links[target]? || (@links[target] = Link.new(target, @messages))
        return unless link.ready?
      end
      switch(target)
    end

    private def switch(target : String) : Nil
      @pending = nil
      unless target == @active
        if old = @links[@active]?
          old.send(RELEASE_FRAME)
          old.used = Time.instant
        end
        @active = target
        @links[target]?.try(&.used = Time.instant)
        @devices.each_value { |device| grab(device) }
        log "input goes to #{target}"
      end
      answer({active: @active}.to_json)
    end

    private def grab(device : Device) : Nil
      device.evdev.grab(!device.clone.nil? || @active != LOCAL)
    rescue ex : RuntimeError
      log "#{device.evdev.caps.name}: #{ex.message}"
    end

    private def answer(reply : String) : Nil
      @waiters.each(&.send(reply))
      @waiters.clear
    end

    # --- links ---

    private def link_up(link : Link) : Nil
      return unless @links[link.peer]?.same?(link)
      @devices.each_value { |device| announce(link, device) }
      log "connected to #{link.peer}"
      try_switch
    end

    private def link_down(link : Link, reason : String) : Nil
      return unless @links[link.peer]?.same?(link)
      @links.delete(link.peer)
      log "#{link.peer}: #{reason}"
      if @active == link.peer
        @active = LOCAL
        @devices.each_value { |device| grab(device) }
        notify("Lost #{link.peer} (#{reason}); input is local again")
      end
      if @pending == link.peer
        @pending = nil
        notify("Cannot reach #{link.peer}: #{reason}")
        answer({error: "cannot reach #{link.peer}: #{reason}"}.to_json)
      end
    end

    private def drop(link : Link, reason : String) : Nil
      link.close
      link_down(link, reason)
    end

    private def announce(link : Link, device : Device) : Nil
      io = IO::Memory.new
      Protocol.device(io, device.id, device.evdev.caps)
      link.send(io.to_slice)
    end

    private def tick : Nil
      now = Time.instant
      @links.values.each do |link|
        next unless link.ready?
        if now - link.last_pong > PONG_TIMEOUT
          drop(link, "no answer for #{PONG_TIMEOUT.total_seconds.to_i} s")
        elsif link.peer != @active && link.peer != @pending && now - link.used > IDLE
          link.close
          @links.delete(link.peer)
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
        elsif evdev.kind.keyboard? && evdev.keys_down?
          evdev.close # grabbing now would leave the key stuck locally; retry later
        else
          add(evdev)
        end
      end
    end

    private def add(evdev : Evdev) : Nil
      @next_id &+= 1
      device = Device.new(@next_id, evdev)
      if device.keyboard?
        device.clone = begin
          Uinput.new(evdev.caps)
        rescue ex : Error | RuntimeError | File::Error
          log "#{evdev.caps.name}: no local clone (#{ex.message}); the hotkey also reaches local programs"
          nil
        end
      end
      @devices[device.id] = device
      grab(device)
      @links.each_value { |link| announce(link, device) if link.ready? }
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

    private def read(device : Device) : Nil
      events = [] of LibInput::Event
      loop do
        event = device.evdev.read
        if event.type == Linux::EV_SYN
          if event.code == Linux::SYN_DROPPED
            events.clear
          elsif event.code == Linux::SYN_REPORT
            events << event
            @messages.send(Frame.new(device.id, events))
            events = [] of LibInput::Event
          end
        elsif Linux::FORWARDED.includes?(event.type)
          events << event
        end
      end
    rescue IO::Error
      @messages.send(DeviceGone.new(device.id))
    end

    # --- control ---

    # Answers a control request; a switch is answered once it happens.
    private def request(message : Request) : Nil
      data = message.data
      reply = case data["cmd"]?.try(&.as_s?)
              when "ping"   then {ok: true}.to_json
              when "status" then status.to_json
              when "switch" then switch_request(data["target"]?.try(&.as_s?) || "", message.reply)
              else               {error: "unknown request"}.to_json
              end
      message.reply.send(reply) if reply
    end

    private def switch_request(target : String, reply : Channel(String)) : String?
      unless target == LOCAL || @targets.includes?(target) || Peers.names.includes?(target)
        return {error: "unknown target '#{target}'; targets: #{cycle.join(", ")}"}.to_json
      end
      return {active: @active}.to_json if target == @active && @pending.nil?
      @pending = target
      @waiters << reply
      try_switch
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
        links: @links.values.map { |link| {peer: link.peer, state: link.state.to_s.downcase} },
      }
    end

    # --- output ---

    private def log(message : String) : Nil
      STDERR.puts message
    end

    private def notify(message : String) : Nil
      log message
      spawn do
        Process.run("notify-send", ["--app-name=peerinput", "peerinput", message])
      rescue File::Error | IO::Error
      end
    end
  end
end
