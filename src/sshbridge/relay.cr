require "json"

module SSHBridge
  # :nodoc:
  #
  # One relayed event: a clipboard copy or a desktop notification.
  struct RelayMessage
    include JSON::Serializable

    enum Kind
      Clipboard
      Notification
    end

    getter kind : Kind
    getter from : String
    getter text : String = ""
    getter app : String = ""
    getter summary : String = ""
    getter body : String = ""

    def initialize(@kind, @from, @text = "", @app = "", @summary = "", @body = "")
    end
  end

  # Mirrors the KDE clipboard (Klipper) and desktop notifications to connected
  # peers over the session D-Bus, and applies the events peers send back.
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

    def initialize(@name : String, @clipboard : Bool, @notifications : Bool, &@deliver : RelayMessage ->)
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

    private def clipboard_changed : Nil
      text = clipboard_text
      return if text.nil? || text.empty? || text == @last_clipboard || text.bytesize > MAX_TEXT
      @last_clipboard = text
      @deliver.call(RelayMessage.new(:clipboard, @name, text: text))
    end

    private def notified(event : JSON::Any) : Nil
      data = event["payload"]["data"].as_a
      return if data[6].as_h.has_key?(HINT)
      @deliver.call(RelayMessage.new(:notification, @name,
        app: data[0].as_s, summary: data[3].as_s, body: data[4].as_s))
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
