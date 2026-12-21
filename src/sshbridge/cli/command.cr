require "option_parser"
require "../version"

module SSHBridge
  # :nodoc:
  #
  # Wrong command-line arguments: the CLI prints the command's help and exits 2.
  class UsageError < Error
    getter command : String?
    getter action : String?

    def initialize(message : String, @command : String? = nil, @action : String? = nil)
      super(message)
    end
  end

  # :nodoc:
  #
  # Too few positionals: carries what was parsed so the interactive menu can
  # ask for the rest.
  class MissingArgument < UsageError
    getter args : Array(String)
    getter options : Hash(String, String)

    def initialize(command : String, @args, @options)
      super("missing argument", command)
    end
  end

  # :nodoc:
  module CLI
    # What a positional argument or flag value holds; drives shell completion.
    enum Arg
      None
      Peer
      Target
      LocalPath
      RemotePath
      Location
      Job
      Choice
      Subcommand
      Text
      Share
      Machine
    end

    # Section of the command list a visible command appears in.
    enum Group
      Setup
      Peers
      Remote
      Files
      Jobs
      Input
    end

    record Flag, short : Char?, long : String, value : String?, description : String, kind : Arg = Arg::None do
      def label : String
        names = (short ? "-#{short}, " : "    ") + "--#{long}"
        value ? "#{names} #{value}" : names
      end

      def matches?(token : String) : Bool
        token == "--#{long}" || token.starts_with?("--#{long}=") || (!short.nil? && token == "-#{short}")
      end
    end

    HELP_FLAG = Flag.new('h', "help", nil, "Show this help")

    # One form of a command that takes an action word first (`share add`).
    # *usage* omits the command and action names; *args* gives the kinds of
    # the positionals after the action word, the last one repeating unless it
    # is `Arg::None`; the first *min* of them are required.
    record Action, name : String, usage : String, args : Array(Arg) = [] of Arg, min : Int32 = 0 do
      def arg(index : Int32) : Arg
        args[index]? || args.last? || Arg::None
      end
    end

    # Parsed command line: positionals and the flags given, by long name.
    record Invocation, args : Array(String), options : Hash(String, String) do
      def flag?(long : String) : Bool
        options.has_key?(long)
      end

      def value(long : String) : String?
        options[long]?
      end
    end

    # One subcommand. *args* gives the kind of each positional, the last one
    # repeating. With *passthrough* = n, the first non-flag word after n
    # positionals starts a verbatim tail (as does `--`), so remote commands
    # keep their own flags. *actions* lists the action words with their own
    # usage, *default* the one assumed when the first word is none of them.
    # *notes* add detail to the command's own help that the one-line *summary*
    # leaves out. With *peer*, the first positional (after the action word) is
    # an optional PEER: when it names no paired peer, the default peer goes
    # there (`PeerStore#default`). Commands without a *group* are hidden from help and completion.
    struct Command
      getter name : String
      getter usage : String
      getter summary : String
      getter min : Int32
      getter max : Int32?
      getter flags : Array(Flag)
      getter args : Array(Arg)
      getter examples : Array(String)
      getter passthrough : Int32?
      getter group : Group?
      getter actions : Array(Action)
      getter default : String?
      getter notes : String?
      getter? peer : Bool

      def initialize(@name, @usage, @summary, @min = 0, @max = 0, *,
                     @flags = [] of Flag, @args = [] of Arg, @choices = [] of String,
                     @examples = [] of String, @passthrough = nil, @group = nil,
                     @actions = [] of Action, @default = nil, @notes = nil, @peer = false,
                     &@action : Invocation ->)
      end

      def hidden? : Bool
        group.nil?
      end

      # The words a `Arg::Choice` positional takes: the action names, if any.
      def choices : Array(String)
        actions.empty? ? @choices : actions.map(&.name)
      end

      def find_action(word : String?) : Action?
        actions.find { |action| action.name == word }
      end

      # The usage line of *action*, or of the whole command without one.
      def usage_line(action : String? = nil) : String
        form = find_action(action)
        return "sshbridge #{name} #{usage}".rstrip unless form
        word = form.name == default ? "[#{form.name}]" : form.name
        "sshbridge #{name} #{word} #{form.usage}".rstrip
      end

      def call(invocation : Invocation) : Nil
        @action.call(invocation)
      end

      # Returns the parsed arguments, or nil when help was asked for.
      def parse(argv : Array(String)) : Invocation?
        head, tail = split(peer? ? with_peer(argv) : argv)
        options = {} of String => String
        positionals = [] of String
        help = false
        parser = OptionParser.new do |parser|
          parser.on("-h", "--help", HELP_FLAG.description) { help = true }
          flags.each do |flag|
            value = flag.value ? " #{flag.value}" : ""
            long = "--#{flag.long}#{value}"
            handler = ->(text : String) { options[flag.long] = text; nil }
            if short = flag.short
              parser.on("-#{short}#{value}", long, flag.description, &handler)
            else
              parser.on(long, flag.description, &handler)
            end
          end
          parser.unknown_args { |before, after| positionals.concat(before).concat(after) }
          parser.invalid_option { |option| raise UsageError.new("unknown option '#{option}'#{Format.suggest(option, flag_names)}", name) }
          parser.missing_option { |option| raise UsageError.new("option '#{option}' needs a value", name) }
        end
        parser.parse(head)
        return if help
        positionals.concat(tail)
        raise MissingArgument.new(name, positionals, options) if positionals.size < min
        check(positionals.size)
        Invocation.new(positionals, options)
      end

      # The kind of the positional at *index*.
      def arg(index : Int32) : Arg
        args[index]? || args.last? || Arg::None
      end

      # Flags this command takes, including `--help`.
      def all_flags : Array(Flag)
        flags + [HELP_FLAG]
      end

      # The command's help text; *color* adds ANSI styles.
      def help(color : Bool = false) : String
        String.build do |io|
          usage = Format.bold("Usage:", color)
          if actions.empty?
            io << usage << ' ' << usage_line
          else
            actions.each_with_index do |action, index|
              io << (index.zero? ? "#{usage} " : "\n       ") << usage_line(action.name)
            end
          end
          io << "\n\n" << summary << ".\n"
          notes.try { |text| io << text << '\n' }
          table = all_flags.map { |flag| {flag.label, flag.description} }
          width = table.max_of(&.[0].size)
          io << '\n' << Format.bold("Options:", color) << '\n'
          table.each { |label, text| io << "  " << Format.tint(label.ljust(width), :cyan, color) << "  " << text << '\n' }
          if actions.empty? && !choices.empty?
            io << '\n' << Format.bold("Choices:", color) << ' ' << choices.join(", ") << '\n'
          end
          unless examples.empty?
            io << '\n' << Format.bold("Examples:", color) << '\n'
            examples.each do |example|
              comment = example.index(" # ") || example.size
              io << "  " << example[0, comment] << Format.dim(example[comment..], color) << '\n'
            end
          end
        end
      end

      private def flag_names : Array(String)
        all_flags.map { |flag| "--#{flag.long}" }
      end

      private def check(count : Int32) : Nil
        max.try { |limit| raise UsageError.new("too many arguments", name) if count > limit }
      end

      # Inserts the default peer where PEER goes unless a paired peer is named
      # there. Stops at the PEER word, so flags of a remote command (`run df
      # -h`) are not read as `--help`.
      private def with_peer(argv : Array(String)) : Array(String)
        words = [] of Int32
        needed = 1
        index = 0
        while index < argv.size && words.size < needed
          token = argv[index]
          break if token == "--"
          if token.starts_with?('-') && token.size > 1
            return argv if HELP_FLAG.matches?(token)
            flag = flags.find(&.matches?(token))
            index += 1 if flag && flag.value && !token.includes?('=')
          else
            if words.empty? && !actions.empty?
              if find_action(token)
                needed = 2
              elsif default.nil?
                return argv
              end
            end
            words << index
          end
          index += 1
        end
        at = words[needed - 1]?
        peers = PeerStore.load
        return argv if at && peers[argv[at]]?
        argv.dup.insert(at || index, peers.default)
      end

      private def split(argv : Array(String)) : {Array(String), Array(String)}
        index = 0
        seen = 0
        while index < argv.size
          token = argv[index]
          return {argv[0...index], argv[index + 1..]} if token == "--"
          if token.starts_with?('-') && token.size > 1
            flag = flags.find(&.matches?(token))
            index += 1 if flag && flag.value && !token.includes?('=')
          else
            limit = passthrough
            return {argv[0...index], argv[index..]} if limit && seen >= limit
            seen += 1
          end
          index += 1
        end
        {argv, [] of String}
      end
    end
  end
end
