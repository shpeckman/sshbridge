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

    # Exit status of a question the user canceled.
    CANCELED = 130

    # Value `#pick` returns for its skip entry.
    SKIP = "-"

    # Width of text inputs; gum crashes measuring a terminal without a size.
    WIDTH = 72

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

    # Ends the program as canceled by the user.
    def cancel : NoReturn
      STDERR.puts "sshbridge: canceled"
      exit CANCELED
    end

    # Asks a yes/no *question*; Enter or end of input picks *default*.
    def confirm(question : String, default : Bool) : Bool
      if gum?
        return gum(["confirm", "--default=#{default}", "--", question], :inherit).success?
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
      return capture(["input", "--password", "--width=#{WIDTH}", "--prompt=#{label}: "]) if gum?
      STDERR.print "#{label}: "
      STDIN.noecho(&.gets).tap { STDERR.puts }
    end

    # Lets the user pick one of *candidates* under *header*, the only one
    # without asking. With *skip*, an entry labeled so comes first and picking
    # it returns "". Nil without gum or when the user backs out.
    def pick(header : String, candidates : Array(Completion::Candidate), skip : String? = nil) : String?
      return unless gum?
      options = labels(candidates)
      options.unshift("(#{skip})\t#{SKIP}") if skip
      return if options.empty?
      value = capture(["choose", "--header=#{header}", "--label-delimiter=\t", "--select-if-one", "--"] + options)
      value == SKIP ? "" : value
    end

    # Lets the user pick any number of *candidates* (x or space toggles);
    # nil without gum or when the user backs out.
    def pick_many(header : String, candidates : Array(Completion::Candidate)) : Array(String)?
      return unless gum?
      return [] of String if candidates.empty?
      capture(["choose", "--no-limit", "--header=#{header}", "--label-delimiter=\t", "--"] + labels(candidates))
        .try(&.lines.reject(&.empty?))
    end

    # Reads a line of text under *header*; nil without gum or when the user
    # backs out.
    def input(header : String, placeholder : String = "") : String?
      return unless gum?
      capture(["input", "--width=#{WIDTH}", "--header=#{header}", "--placeholder=#{placeholder}"]).try(&.strip)
    end

    # "word  description" labels padded to one column, each followed by a tab
    # and the word gum prints when it is picked.
    private def labels(candidates : Array(Completion::Candidate)) : Array(String)
      width = candidates.max_of?(&.word.size) || 0
      candidates.map do |candidate|
        label = candidate.description.presence.try { |text| "#{candidate.word.ljust(width)}  #{text}" } || candidate.word
        "#{label}\t#{candidate.word}"
      end
    end

    private def capture(args : Array(String)) : String?
      output = IO::Memory.new
      gum(args, output).success? ? output.to_s.chomp : nil
    end

    # Runs gum on the terminal; Ctrl-C there cancels the whole command.
    private def gum(args : Array(String), output : Process::Stdio) : Process::Status
      path = executable || raise Error.new("gum is not installed")
      status = Process.run(path, args, input: :inherit, output: output, error: :inherit)
      cancel if status.exit_code? == CANCELED || status.signal_exit?
      status
    end
  end
end
