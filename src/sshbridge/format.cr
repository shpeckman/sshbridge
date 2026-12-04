module SSHBridge
  # :nodoc:
  module Format
    extend self

    # Returns a compact age such as "42s", "5m", "3h" or "2d".
    def duration(span : Time::Span) : String
      seconds = span.total_seconds.to_i
      case seconds
      when ...60     then "#{seconds.clamp(0, 59)}s"
      when ...3600   then "#{seconds // 60}m"
      when ...86_400 then "#{seconds // 3600}h"
      else                "#{seconds // 86_400}d"
      end
    end

    def ago(time : Time?, now : Time = Time.utc) : String
      time ? "#{duration(now - time)} ago" : "never"
    end

    # Left-aligned columns separated by two spaces, header first.
    def table(header : Array(String), rows : Array(Array(String))) : String
      all = [header] + rows
      widths = header.size.times.map { |column| all.max_of(&.[column].size) }.to_a
      String.build do |io|
        all.each do |row|
          io << row.map_with_index { |cell, column| cell.ljust(widths[column]) }.join("  ").rstrip << '\n'
        end
      end
    end
  end
end
