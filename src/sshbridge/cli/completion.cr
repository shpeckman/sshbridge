module SSHBridge
  # :nodoc:
  #
  # Shell completion. The scripts are thin: each shell passes the command line
  # up to the cursor to `sshbridge __complete`, which prints one candidate per
  # line, optionally followed by a tab and a description. A first line of
  # `FILES` asks the shell to add local file names.
  module Completion
    extend self

    REMOTE_TIMEOUT = 3

    # A completion word and what it stands for.
    record Candidate, word : String, description : String? = nil do
      def to_s(io : IO) : Nil
        io << word
        description.presence.try { |text| io << '\t' << text }
      end
    end

    FILES = Candidate.new(":files")

    BASH = <<-'BASH'
      _sshbridge() {
        local cur="${COMP_WORDS[COMP_CWORD]}" line="${COMP_LINE:0:COMP_POINT}"
        local IFS=$'\n' out
        out=($(sshbridge __complete "$line" 2>/dev/null))
        COMPREPLY=()
        if [[ "${out[0]}" == ":files" ]]; then
          out=("${out[@]:1}")
          compopt -o filenames 2>/dev/null
          COMPREPLY=($(compgen -f -- "$cur"))
        fi
        out=("${out[@]%%$'\t'*}")
        # bash splits words at ':'; drop the part before the cursor word.
        local word="${line##*[[:space:]]}"
        local strip="${word:0:${#word}-${#cur}}"
        COMPREPLY+=("${out[@]#"$strip"}")
        if [[ ${#COMPREPLY[@]} -eq 1 && "${COMPREPLY[0]}" == *[:/] ]]; then
          compopt -o nospace 2>/dev/null
        fi
      }
      complete -F _sshbridge sshbridge
      BASH

    ZSH = <<-'ZSH'
      #compdef sshbridge
      _sshbridge() {
        local line="${(j: :)words[1,CURRENT]}" entry word colon='\:'
        local -a out cont plain
        out=("${(@f)$(sshbridge __complete "$line" 2>/dev/null)}")
        out=(${out:#})
        if [[ "${out[1]}" == ":files" ]]; then
          shift out
          _files
        fi
        # "word<TAB>text" becomes _describe's "word:text", colons in word escaped.
        for entry in $out; do
          word="${entry%%$'\t'*}"
          entry="${word//:/$colon}${${entry:${#word}}/$'\t'/:}"
          if [[ "$word" == *[:/] ]]; then cont+=("$entry"); else plain+=("$entry"); fi
        done
        (( $#plain )) && _describe -t values value plain
        (( $#cont )) && _describe -t values value cont -S ''
        return 0
      }
      if [[ "$funcstack[1]" == _sshbridge ]]; then
        _sshbridge "$@"
      else
        compdef _sshbridge sshbridge
      fi
      ZSH

    FISH = <<-'FISH'
      function __sshbridge_complete
          set -l out (sshbridge __complete (commandline -cp) 2>/dev/null)
          if test "$out[1]" = ":files"
              set -e out[1]
              __fish_complete_path (commandline -ct)
          end
          printf '%s\n' $out
      end
      complete -c sshbridge -f -a '(__sshbridge_complete)'
      FISH

    SCRIPTS = {"bash" => BASH, "zsh" => ZSH, "fish" => FISH}

    def script(shell : String) : String
      SCRIPTS[shell]? || raise UsageError.new("unsupported shell '#{shell}' (bash, zsh or fish)", "completion")
    end

    # Returns the candidates for the last word of *line*, a command line that
    # starts with the program name.
    def candidates(line : String) : Array(Candidate)
      words = line.split(/\s+/, remove_empty: true)
      words << "" if line.empty? || line[-1].whitespace?
      words.shift if words.size > 1
      current = words.pop
      return filter(commands + peers, current) if words.empty?
      command = CLI.find(words.first) || return [] of Candidate
      before = words[1..]
      if current.starts_with?('-') && !past_passthrough?(command, before)
        return filter(command.all_flags.map { |flag| Candidate.new("--#{flag.long}", flag.description) }, current)
      end
      if (previous = before.last?) && (flag = command.flags.find(&.matches?(previous))) && flag.value
        return complete(flag.kind, command, positionals(command, before[0...-1]), current)
      end
      args = positionals(command, before)
      return complete(command.arg(args.size), command, args, current) if command.actions.empty?
      if action = command.find_action(args.first?)
        complete(action.arg(args.size - 1), command, args[1..], current)
      elsif args.empty?
        fallback = command.find_action(command.default).try { |action| complete(action.arg(0), command, args, current) }
        filter(choices(command), current) + (fallback || [] of Candidate)
      else
        command.find_action(command.default).try { |action| complete(action.arg(args.size), command, args, current) } || [] of Candidate
      end
    end

    # The values a positional of *kind* takes, for the interactive menu;
    # empty for kinds that take free text or paths.
    def values(kind : CLI::Arg, command : CLI::Command) : Array(Candidate)
      kind.local_path? || kind.location? ? [] of Candidate : complete(kind, command, [] of String, "")
    end

    private def complete(kind : CLI::Arg, command : CLI::Command, positionals : Array(String), current : String) : Array(Candidate)
      case kind
      in .peer?, .target? then filter(peers, current)
      in .job?            then filter(jobs, current)
      in .choice?         then filter(choices(command), current)
      in .share?          then filter(shares, current)
      in .machine?        then filter(peers + [Candidate.new("local", "this machine")], current)
      in .subcommand?     then filter(commands, current)
      in .local_path?     then [FILES]
      in .remote_path?    then positionals.first?.try { |peer| remote(peer, current) } || [] of Candidate
      in .location?       then location(current)
      in .none?, .text?   then [] of Candidate
      end
    end

    # `cp` arguments: a `PEER:path` completes remotely, anything else offers
    # local files plus `PEER:` prefixes.
    private def location(current : String) : Array(Candidate)
      if target = (Copy.remote(current) rescue nil)
        peer, path = target
        prefix = current.starts_with?(':') ? "" : peer
        return remote(peer, path).map { |entry| Candidate.new("#{prefix}:#{entry.word}") } if PeerStore.load[peer]?
      end
      [FILES] + filter(peers.map { |peer| peer.copy_with(word: "#{peer.word}:") }, current)
    end

    # Lists *peer*'s directory entries matching *partial* over ssh.
    private def remote(peer : String, partial : String) : Array(Candidate)
      return [] of Candidate unless PeerStore.load[peer]?
      cut = partial.rindex('/')
      directory = cut ? partial[0..cut] : ""
      output = IO::Memory.new
      args = SSH.args("-o", "BatchMode=yes", "-o", "ConnectTimeout=#{REMOTE_TIMEOUT}", "--", peer,
        "command ls -1Ap -- #{quote(directory.presence || ".")}")
      status = Process.run("ssh", args, input: :close, output: output, error: :close)
      return [] of Candidate unless status.success?
      filter(output.to_s.lines.map { |entry| Candidate.new(directory + entry) }, partial)
    rescue File::Error | IO::Error
      [] of Candidate
    end

    # The visible commands, described by their summaries.
    def commands : Array(Candidate)
      CLI.visible.map { |command| Candidate.new(command.name, command.summary) }
    end

    # A command's choices, described by their action's usage when they have one.
    private def choices(command : CLI::Command) : Array(Candidate)
      command.choices.map { |choice| Candidate.new(choice, command.find_action(choice).try(&.usage)) }
    end

    private def shares : Array(Candidate)
      ShareStore.load.shares.values.map { |share| Candidate.new(share.name, share.path) }
    rescue Error | File::Error | IO::Error
      [] of Candidate
    end

    private def positionals(command : CLI::Command, words : Array(String)) : Array(String)
      result = [] of String
      skip = false
      words.each do |word|
        if skip
          skip = false
        elsif word.starts_with?('-') && word.size > 1 && result.size <= (command.passthrough || Int32::MAX)
          flag = command.flags.find(&.matches?(word))
          skip = !flag.nil? && !flag.value.nil? && !word.includes?('=')
        else
          result << word
        end
      end
      result
    end

    private def past_passthrough?(command : CLI::Command, words : Array(String)) : Bool
      limit = command.passthrough || return false
      positionals(command, words).size > limit
    end

    # Paired peers, described by the route the daemon reports.
    private def peers : Array(Candidate)
      routes = Control.status?.try(&.peers.to_h { |peer| {peer.name, peer.reach} }) || {} of String => String
      PeerStore.load.peers.keys.map do |name|
        Candidate.new(name, routes[name]?.try { |route| "peer, #{route}" } || "peer")
      end
    rescue Error
      [] of Candidate
    end

    private def jobs : Array(Candidate)
      reply = Control.request?("jobs") || return [] of Candidate
      Array(Job).from_json(reply).sort_by(&.id).reverse!.map do |job|
        Candidate.new(job.id.to_s, "#{job.state.to_s.downcase}: #{job.label}")
      end
    rescue JSON::ParseException
      [] of Candidate
    end

    private def filter(candidates : Array(Candidate), prefix : String) : Array(Candidate)
      candidates.select(&.word.starts_with?(prefix))
    end

    private def quote(text : String) : String
      "'#{text.gsub('\'', %('\\''))}'"
    end
  end
end
