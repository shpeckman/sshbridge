module SSHBridge
  # :nodoc:
  #
  # The interactive CLI on a gum terminal: `sshbridge` without arguments
  # picks a command, its action, options and arguments, and a command missing
  # arguments asks for them. Everything comes from `CLI::COMMANDS`: each
  # question follows the `CLI::Arg` kind of its positional, so new commands
  # need nothing here. The answers become a command line that runs as if typed.
  module Menu
    extend self

    alias Arg = CLI::Arg
    alias Candidate = Completion::Candidate

    # One positional the menu asks for: its kind, how many values it needs
    # at least, and whether it takes more than one.
    record Slot, kind : Arg, least : Int32, repeat : Bool

    # A planned command line: positionals from *tail* on follow `--`.
    record Line, command : String, action : String?, flags : Array(String), args : Array(String), tail : Int32? do
      def argv : Array(String)
        words = [command]
        action.try { |word| words << word }
        words.concat(flags)
        args.each_with_index do |word, index|
          words << "--" if index == tail
          words << word
        end
        words
      end
    end

    # What a question about each kind of positional asks for.
    NOUNS = {
      Arg::Peer       => "peer",
      Arg::Target     => "machine to pair with",
      Arg::Job        => "job",
      Arg::Choice     => "action",
      Arg::Share      => "share",
      Arg::Machine    => "input target",
      Arg::Subcommand => "command",
      Arg::LocalPath  => "local path",
      Arg::RemotePath => "path on the peer, relative to its home",
      Arg::Location   => "local path, PEER:PATH or :PATH (the last one is the destination)",
      Arg::Text       => "text",
    }

    # Kinds answered by typing rather than picking.
    TYPED = {Arg::LocalPath, Arg::RemotePath, Arg::Location, Arg::Text}

    # Flags the menu leaves out: output for scripts, and help.
    HIDDEN_FLAGS = %w(json help)

    # Entry of the pair question that asks for an address instead.
    ADDRESS = "address"

    # Asks for a command and everything it takes; returns its argv.
    def ask : Array(String)
      name = Prompt.pick("sshbridge #{VERSION}", Completion.commands).presence || Prompt.cancel
      command = CLI.find(name) || Prompt.cancel
      action = ask_action(command)
      flags = ask_flags(command, action)
      args, tail = ask_slots(command, action, [] of String)
      Line.new(command.name, action.try(&.name), flags, args, tail).argv
    end

    # Asks for what *command* lacks after the positionals *given* and the
    # flags *options* it was called with; returns the completed argv.
    def fill(command : CLI::Command, given : Array(String), options : Hash(String, String)) : Array(String)
      rest = given.dup
      action = command.find_action(rest.first?).try { rest.shift; command.find_action(given.first) } || ask_action(command)
      flags = options.flat_map do |long, value|
        command.flags.find(&.long.==(long)).try(&.value) ? ["--#{long}", value] : ["--#{long}"]
      end
      args, tail = ask_slots(command, action, rest)
      Line.new(command.name, action.try(&.name), flags, args, tail).argv
    end

    # Prints *argv* as the command line the menu runs.
    def echo(argv : Array(String)) : Nil
      puts Format.dim("$ sshbridge #{Process.quote(argv)}", Format.color?)
    end

    # The positionals of *command*, or of its *action*.
    def slots(command : CLI::Command, action : CLI::Action?) : Array(Slot)
      if action
        kinds = action.args.take_while { |kind| !kind.none? }
        repeat = !kinds.empty? && kinds.size == action.args.size
        min = action.min
      elsif max = command.max
        kinds = Array.new(max) { |index| command.arg(index) }
        repeat = false
        min = command.min
      else
        kinds = command.args
        repeat = true
        min = command.min
      end
      kinds.map_with_index do |kind, index|
        last = repeat && index == kinds.size - 1
        least = (min - index).clamp(0, last ? Int32::MAX : 1)
        least = 1 if kind.peer? && command.peer? && index == 0
        Slot.new(kind, least, last)
      end
    end

    private def ask_action(command : CLI::Command) : CLI::Action?
      return if command.actions.empty?
      word = Prompt.pick("sshbridge #{command.name}: #{command.summary}", Completion.values(Arg::Choice, command)).presence
      command.find_action(word) || Prompt.cancel
    end

    # Offers the flags the usage line of *command* or *action* names.
    private def ask_flags(command : CLI::Command, action : CLI::Action?) : Array(String)
      usage = command.usage_line(action.try(&.name))
      offered = command.flags.select { |flag| !HIDDEN_FLAGS.includes?(flag.long) && mentions?(usage, flag) }
      return [] of String if offered.empty?
      picked = Prompt.pick_many("#{usage}\noptions (x toggles, enter accepts)",
        offered.map { |flag| Candidate.new("--#{flag.long}", flag.description) }) || Prompt.cancel
      picked.flat_map do |word|
        flag = offered.find { |candidate| "--#{candidate.long}" == word } || next [] of String
        next [word] unless value = flag.value
        [word, typed("#{usage}\n#{word} #{value}: #{flag.description}", flag.kind, true)]
      end
    end

    private def mentions?(usage : String, flag : CLI::Flag) : Bool
      names = [Regex.escape("--#{flag.long}")]
      flag.short.try { |short| names << Regex.escape("-#{short}") }
      usage.matches?(/(?:^|[\s\[|])(?:#{names.join('|')})(?=[\s\]|=]|$)/)
    end

    # Asks for the slots *given* leaves open; returns the positionals and the
    # index of the first one after `--`.
    private def ask_slots(command : CLI::Command, action : CLI::Action?, given : Array(String)) : {Array(String), Int32?}
      args = given.dup
      tail = nil
      usage = command.usage_line(action.try(&.name))
      slots(command, action).each_with_index do |slot, index|
        have = (given.size - index).clamp(0, slot.repeat ? Int32::MAX : 1)
        next if have > 0 && (!slot.repeat || slot.kind.text?)
        header = "#{usage}\n#{NOUNS[slot.kind]}"
        values = ask(command, slot, header, (slot.least - have).clamp(0, nil))
        tail = args.size if slot.kind.text? && command.passthrough && !values.empty? && tail.nil?
        args.concat(values)
      end
      {args, tail}
    end

    private def ask(command : CLI::Command, slot : Slot, header : String, least : Int32) : Array(String)
      return target(header) if slot.kind.target?
      if TYPED.includes?(slot.kind)
        return [typed(header, slot.kind, least > 0)].reject(&.empty?) if !slot.repeat || slot.kind.text?
        values = [] of String
        loop do
          value = typed("#{header} (#{values.size < least ? "required" : "empty to finish"})", slot.kind, values.size < least)
          break if value.empty?
          values << value
        end
        return values
      end
      candidates = Completion.values(slot.kind, command)
      raise Error.new("no #{NOUNS[slot.kind]} to choose from") if candidates.empty? && least > 0
      if slot.repeat
        loop do
          picked = Prompt.pick_many("#{header} (x toggles, enter accepts)", candidates) || Prompt.cancel
          return picked if picked.size >= least
        end
      end
      [Prompt.pick(header, candidates, least > 0 ? nil : "leave out") || Prompt.cancel].reject(&.empty?)
    end

    # Pairing target: a machine the daemon sees but has not paired, an
    # address, or none to wait for a request.
    private def target(header : String) : Array(String)
      unpaired = Control.status?.try(&.peers.select { |peer| peer.online && !peer.paired }) || [] of PeerStatus
      candidates = unpaired.map { |peer| Candidate.new(peer.name, peer.address) }
      candidates << Candidate.new(ADDRESS, "type its LAN or Tailscale IP")
      choice = Prompt.pick(header, candidates, "wait for a pairing request") || Prompt.cancel
      return [typed("#{header}\nIP address", Arg::Text, true)] if choice == ADDRESS
      [choice].reject(&.empty?)
    end

    # Reads a typed value; *required* asks again while it is empty. A local
    # path starting with ~ becomes one in the home directory.
    private def typed(header : String, kind : Arg, required : Bool) : String
      loop do
        value = Prompt.input(header, NOUNS[kind]? || "") || Prompt.cancel
        next if required && value.empty?
        return local?(kind, value) ? home(value) : value
      end
    end

    private def local?(kind : Arg, value : String) : Bool
      kind.local_path? || (kind.location? && !value.starts_with?(':') && Copy.remote(value).nil?)
    end

    private def home(path : String) : String
      return Path.home.to_s if path == "~"
      path.starts_with?("~/") ? (Path.home / path[2..]).to_s : path
    end
  end
end
