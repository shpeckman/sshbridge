module SSHBridge
  # :nodoc:
  #
  # Questions asked on the terminal. With gum (github.com/charmbracelet/gum)
  # on PATH they use its widgets, else plain text prompts. Without a
  # terminal on stdin and stdout, gum is never used.
  module Prompt
    extend self

    # Environment variable that keeps the plain prompts when set to "0".
    SWITCH = "SSHBRIDGE_GUM"

    # Exit status of a question the user canceled (Ctrl-C in gum).
    CANCELED = 130

    @@executable : String?
    @@searched = false

    # Path of the gum program, or nil when it is not on PATH.
    def executable : String?
      return @@executable if @@searched
      @@searched = true
      @@executable = Process.find_executable("gum")
    end

    # Whether questions use gum: installed, not switched off, and a capable
    # terminal on stdin and stdout.
    def gum? : Bool
      terminal? && ENV[SWITCH]? != "0" && ENV["TERM"]? != "dumb" && !executable.nil?
    end

    def terminal? : Bool
      STDIN.tty? && STDOUT.tty?
    end

    # Asks a yes/no *question*; Enter or end of input picks *default*.
    def confirm(question : String, default : Bool) : Bool
      if gum?
        status = gum(["confirm", "--default=#{default}", "--", question], :inherit)
        return status.success?
      end
      print "#{question} #{default ? "[Y/n]" : "[y/N]"} "
      STDOUT.flush
      answer?(STDIN.gets, default)
    end

    # Reads a typed yes/no answer: y/yes or n/no in any case, anything else
    # (including nil at end of input) is *default*.
    def answer?(line : String?, default : Bool) : Bool
      case line.try(&.strip.downcase)
      when "y", "yes" then true
      when "n", "no"  then false
      else                 default
      end
    end

    # Reads a password without echo, showing *label*; nil at end of input.
    def password(label : String) : String?
      return capture(["input", "--password", "--prompt=#{label}: "]) if gum?
      STDERR.print "#{label}: "
      STDIN.noecho(&.gets).tap { STDERR.puts }
    end

    # Lets the user pick one of *options* under *header*; nil without gum.
    def choose(header : String, options : Array(String)) : String?
      return unless gum?
      capture(["choose", "--header=#{header}", "--"] + options).presence
    end

    private def capture(args : Array(String)) : String?
      output = IO::Memory.new
      gum(args, output).success? ? output.to_s.chomp : nil
    end

    private def gum(args : Array(String), output : Process::Stdio) : Process::Status
      path = executable || raise Error.new("gum is not installed")
      status = Process.run(path, args, input: :inherit, output: output, error: :inherit)
      if status.exit_code? == CANCELED || status.signal_exit?
        STDERR.puts "sshbridge: canceled"
        exit CANCELED
      end
      status
    end
  end
end
