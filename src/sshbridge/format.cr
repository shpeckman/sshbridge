require "colorize"
require "levenshtein"

module SSHBridge
  # :nodoc:
  module Format
    extend self

    # First words of a cell that get a color in TTY tables.
    TINTS = {
      "online"      => :green,
      "connected"   => :green,
      "lan"         => :green,
      "tailnet"     => :cyan,
      "done"        => :green,
      "running"     => :cyan,
      "queued"      => :yellow,
      "connecting"  => :yellow,
      "retrying"    => :yellow,
      "offline"     => :red,
      "failed"      => :red,
      "interrupted" => :red,
      "cancelled"   => :dark_gray,
      "yes"         => :green,
      "no"          => :dark_gray,
      "ok"          => :green,
      "warn"        => :yellow,
      "FAIL"        => :red,
    } of String => Symbol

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

    # Whether standard output takes ANSI colors.
    def color? : Bool
      STDOUT.tty? && !ENV.has_key?("NO_COLOR") && ENV["TERM"]? != "dumb"
    end

    # Left-aligned columns separated by two spaces, header first. *notes* maps
    # a row index to a line printed under that row; *color* tints known words.
    def table(header : Array(String), rows : Array(Array(String)), notes : Hash(Int32, String)? = nil, color : Bool = false) : String
      all = [header] + rows
      widths = header.size.times.map { |column| all.max_of(&.[column].size) }.to_a
      String.build do |io|
        all.each_with_index do |row, index|
          line = row.map_with_index { |cell, column| cell.ljust(widths[column]) }.join("  ").rstrip
          io << (color ? paint(line, row, widths, index == 0) : line) << '\n'
          notes.try(&.[index - 1]?).try { |note| io << "  └ " << (color ? note.colorize(:dark_gray) : note) << '\n' } if index > 0
        end
      end
    end

    # Bold text when *color* is set.
    def bold(text : String, color : Bool) : String
      color ? text.colorize.bold.to_s : text
    end

    # Dim text when *color* is set.
    def dim(text : String, color : Bool) : String
      color && !text.empty? ? text.colorize.dim.to_s : text
    end

    # Text in the color *tint* when *color* is set.
    def tint(text : String, tint : Symbol, color : Bool) : String
      color ? text.colorize(tint).to_s : text
    end

    # Returns " Did you mean 'x'?" for the closest of *candidates*, or "".
    def suggest(word : String, candidates : Enumerable(String)) : String
      Levenshtein.find(word, candidates).try { |match| " Did you mean '#{match}'?" } || ""
    end

    private def paint(line : String, row : Array(String), widths : Array(Int32), header : Bool) : String
      return line.colorize.bold.to_s if header
      String.build do |io|
        row.each_with_index do |cell, column|
          io << "  " if column > 0
          word = cell.split(' ', 2).first
          tint = TINTS[word]?
          padded = column == row.size - 1 ? cell : cell.ljust(widths[column])
          io << (tint ? word.colorize(tint) : word) << padded[word.size..]
        end
      end.rstrip
    end
  end
end
