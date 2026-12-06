require "json"

module SSHBridge::Input
  # :nodoc:
  #
  # Width of this machine's desktop in logical pixels: the span of all enabled
  # outputs from KScreen, else the widest connected output's native mode.
  module Screen
    # KScreen rotations that turn an output on its side (left, right).
    SIDEWAYS = {2_i64, 8_i64}

    def self.width : Int32?
      kscreen || drm
    end

    private def self.kscreen : Int32?
      env = {} of String => String
      unless ENV["WAYLAND_DISPLAY"]?
        dir = ENV["XDG_RUNTIME_DIR"]? || return
        socket = Dir.glob(File.join(dir, "wayland-*")).reject(&.ends_with?(".lock")).first? || return
        env["WAYLAND_DISPLAY"] = File.basename(socket)
      end
      output = IO::Memory.new
      status = Process.run("kscreen-doctor", ["-j"], env: env, output: output, error: Process::Redirect::Close)
      return unless status.success?
      spans = JSON.parse(output.to_s)["outputs"].as_a.compact_map { |entry| span(entry) }
      return if spans.empty?
      spans.max_of(&.[1]) - spans.min_of(&.[0])
    rescue File::Error | IO::Error | JSON::ParseException | KeyError | TypeCastError
      nil
    end

    # The horizontal logical extent {left, right} of one enabled output.
    private def self.span(entry : JSON::Any) : Tuple(Int32, Int32)?
      return unless entry["enabled"]?.try(&.as_bool?)
      mode = entry["modes"].as_a.find { |candidate| candidate["id"] == entry["currentModeId"]? } || return
      size = mode["size"]
      pixels = SIDEWAYS.includes?(entry["rotation"]?.try(&.as_i64?)) ? size["height"].as_i : size["width"].as_i
      scale = entry["scale"]?.try { |value| value.as_f? || value.as_i64?.try(&.to_f) } || 1.0
      left = entry["pos"]["x"].as_i
      {left, left + (pixels / scale).round.to_i}
    end

    private def self.drm : Int32?
      Dir.glob("/sys/class/drm/card*-*/status").compact_map { |status|
        next unless File.read(status).strip == "connected"
        File.read_lines(File.join(File.dirname(status), "modes")).first?.try(&.split('x').first.to_i?)
      }.max?
    rescue File::Error | IO::Error
      nil
    end
  end
end
