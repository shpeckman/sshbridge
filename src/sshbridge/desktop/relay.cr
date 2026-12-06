require "json"
require "random/secure"

module SSHBridge
  # :nodoc:
  #
  # One relayed event: a clipboard copy (text, image or files) or a desktop
  # notification. On the wire it is a JSON line; an image's *size* bytes
  # follow it.
  struct RelayMessage
    include JSON::Serializable

    enum Kind
      Clipboard
      Notification
      Image
      Files
    end

    getter kind : Kind
    getter from : String
    getter text : String = ""
    getter app : String = ""
    getter summary : String = ""
    getter body : String = ""
    getter mime : String = ""
    getter size : Int64 = 0
    getter paths : Array(String) = [] of String
    # Local file holding an image's bytes between the relay command and the daemon.
    property file : String = ""

    def initialize(@kind, @from, @text = "", @app = "", @summary = "", @body = "",
                   @mime = "", @size = 0_i64, @paths = [] of String)
    end

    # Reads a message and, for an image, stores its bytes in a private file
    # under the runtime directory.
    def self.receive(io : IO) : RelayMessage
      line = io.gets || raise Error.new("relay: empty event")
      message = from_json(line)
      return message unless message.kind.image?
      raise Error.new("relay: image too large") unless 0 < message.size <= Clipboard::MAX_IMAGE
      Dir.mkdir_p(Paths.runtime_dir, 0o700)
      path = Paths.runtime_dir / "clipboard-#{Random::Secure.hex(8)}"
      File.open(path, "w", 0o600) do |file|
        copied = IO.copy(io, file, message.size)
        raise Error.new("relay: image truncated") unless copied == message.size
      end
      message.file = path.to_s
      message
    rescue ex : JSON::Error
      raise Error.new("relay: invalid event (#{ex.message})")
    end

    # Sends the message, followed by *data*, to *peer*'s relay over its
    # master connection. Returns the failure, or nil.
    def deliver(peer : String, data : Bytes? = nil) : String?
      input = IO::Memory.new
      input << to_json << '\n'
      input.write(data) if data
      input.rewind
      args = SSH.args("-o", "BatchMode=yes", "--", peer, "sshbridge", "relay")
      error = IO::Memory.new
      status = Process.run("ssh", args, input: input, output: Process::Redirect::Close, error: error)
      status.success? ? nil : error.to_s.strip.presence || "ssh exited #{status.exit_code}"
    rescue ex : IO::Error | File::NotFoundError
      ex.message || "ssh failed"
    end
  end

  # Mirrors the KDE clipboard (Klipper) and desktop notifications to connected
  # peers over the session D-Bus, and applies the events peers send back.
  # Images go through wl-clipboard; copied files wait for
  # .
  private class Relay
    # Hint that marks notifications this relay posted, so they are not echoed.
    HINT = "x-sshbridge-relay"
    # Largest clipboard text that is relayed.
    MAX_TEXT = 512 * 1024

    KLIPPER = {"org.kde.klipper", "/klipper", "org.kde.klipper.klipper"}
    NOTIFY  = {"org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "Notify"}
    MATCHES = [
      "type='signal',interface='org.kde.klipper.klipper',member='clipboardHistoryUpdated'",
      "type='method_call',interface='org.freedesktop.Notifications',member='Notify'",
    ]

    @last_clipboard : String?
    @last_image : String?

    def initialize(@name : String, @clipboard : Bool, @notifications : Bool, &@deliver : RelayMessage, Bytes? ->)
    end

    def start : Nil
      return unless @clipboard || @notifications
      @last_clipboard = clipboard_text if @clipboard
      spawn supervise
    end

    # Applies an event received from a peer.
    def apply(message : RelayMessage) : Nil
      case message.kind
      in .clipboard?
        return unless @clipboard
        @last_clipboard = message.text
        busctl("call", *KLIPPER, "setClipboardContents", "s", message.text)
      in .image?
        apply_image(message)
      in .files?
        Clipboard.receive(message.from, message.paths) if @clipboard
      in .notification?
        return unless @notifications
        app = message.app.presence || "sshbridge"
        busctl("call", *NOTIFY, "susssasa{sv}i", "#{app} (#{message.from})", "0", "",
          message.summary, message.body, "0", "1", HINT, "b", "true", "-1")
      end
    end

    # Restarts the bus monitor if it dies, e.g. while the session bus restarts.
    private def supervise : Nil
      loop do
        monitor
        sleep 5.seconds
      end
    end

    private def monitor : Nil
      args = %w(--user monitor --json=short) + MATCHES.flat_map { |match| ["--match", match] }
      Process.run("busctl", args, output: Process::Redirect::Pipe, error: Process::Redirect::Close) do |process|
        process.output.each_line { |line| dispatch(line) }
      end
    rescue ex : File::NotFoundError | IO::Error
      Log.warn { "relay: busctl unavailable (#{ex.message})" }
    end

    private def dispatch(line : String) : Nil
      event = JSON.parse(line)
      case event["member"]?.try(&.as_s?)
      when "clipboardHistoryUpdated" then clipboard_changed if @clipboard
      when "Notify"                  then notified(event) if @notifications
      end
    rescue JSON::ParseException | TypeCastError | KeyError | IndexError
      # not an event we relay
    end

    private def apply_image(message : RelayMessage) : Nil
      return if message.file.empty?
      data = File.read(message.file).to_slice
      return unless @clipboard
      @last_image = Clipboard.digest(data)
      Clipboard.write(message.mime, data)
    ensure
      File.delete?(message.file) unless message.file.empty?
    end

    # Sends images right away and text through Klipper; files stay until a
    # push, but their text form is remembered so it is not relayed as text.
    private def clipboard_changed : Nil
      text = clipboard_text
      types = Clipboard.available? ? Clipboard.types : nil
      if types && Clipboard.files(types)
        @last_clipboard = text
      elsif types && (mime = Clipboard.image_type(types))
        @last_clipboard = text
        image_changed(mime)
      else
        return if text.nil? || text.empty? || text == @last_clipboard || text.bytesize > MAX_TEXT
        @last_clipboard = text
        @deliver.call(RelayMessage.new(:clipboard, @name, text: text), nil)
      end
    end

    private def image_changed(mime : String) : Nil
      data = Clipboard.read(mime, Clipboard::MAX_IMAGE) || return
      digest = Clipboard.digest(data)
      return if digest == @last_image
      @last_image = digest
      @deliver.call(RelayMessage.new(:image, @name, mime: mime, size: data.size.to_i64), data)
    end

    private def notified(event : JSON::Any) : Nil
      data = event["payload"]["data"].as_a
      return if data[6].as_h.has_key?(HINT)
      @deliver.call(RelayMessage.new(:notification, @name,
        app: data[0].as_s, summary: data[3].as_s, body: data[4].as_s), nil)
    end

    # Shows a desktop notification on this machine only; the hint keeps it
    # from being relayed.
    def notify(summary : String, body : String) : Nil
      busctl("call", *NOTIFY, "susssasa{sv}i", "sshbridge", "0", "", summary, body, "0", "1", HINT, "b", "true", "-1")
    end

    private def clipboard_text : String?
      output = busctl("call", *KLIPPER, "getClipboardContents", json: true)
      output.try { |json| JSON.parse(json)["data"][0].as_s }
    rescue JSON::ParseException | TypeCastError | KeyError | IndexError
      nil
    end

    private def busctl(*args : String, json : Bool = false) : String?
      output = IO::Memory.new
      flags = json ? %w(--user --json=short) : %w(--user)
      status = Process.run("busctl", flags + args.to_a, output: output, error: Process::Redirect::Close)
      status.success? ? output.to_s : nil
    rescue File::NotFoundError | IO::Error
      nil
    end
  end
end
