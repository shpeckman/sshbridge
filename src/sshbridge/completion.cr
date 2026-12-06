module SSHBridge
  # :nodoc:
  #
  # Shell completion. The scripts are thin: each shell passes the command line
  # up to the cursor to `sshbridge __complete`, which prints one candidate per
  # line. A first line of `FILES` asks the shell to add local file names.
  module Completion
    extend self

    FILES          = ":files"
    REMOTE_TIMEOUT = 3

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
        local line="${(j: :)words[1,CURRENT]}"
        local -a out cont plain
        out=("${(@f)$(sshbridge __complete "$line" 2>/dev/null)}")
        out=(${out:#})
        if [[ "${out[1]}" == ":files" ]]; then
          shift out
          _files
        fi
        cont=(${(M)out:#*[:/]})
        plain=(${out:#*[:/]})
        (( $#plain )) && compadd -- $plain
        (( $#cont )) && compadd -S '' -- $cont
        return 0
      }
      compdef _sshbridge sshbridge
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
    def candidates(line : String) : Array(String)
      words = line.split(/\s+/, remove_empty: true)
      words << "" if line.empty? || line[-1].whitespace?
      words.shift if words.size > 1
      current = words.pop
      return filter(CLI.visible.map(&.name) + peer_names, current) if words.empty?
      command = CLI.find(words.first) || return [] of String
      before = words[1..]
      if current.starts_with?('-') && !past_passthrough?(command, before)
        return filter(command.all_flags.map { |flag| "--#{flag.long}" }, current)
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
        filter(command.choices, current) + (fallback || [] of String)
      else
        command.find_action(command.default).try { |action| complete(action.arg(args.size), command, args, current) } || [] of String
      end
    end

    private def complete(kind : CLI::Arg, command : CLI::Command, positionals : Array(String), current : String) : Array(String)
      case kind
      in .peer?, .target?   then filter(peer_names, current)
      in .job?              then filter(job_ids, current)
      in .choice?           then filter(command.choices, current)
      in .share?            then filter(share_names, current)
      in .machine?          then filter(peer_names + ["local"], current)
      in .subcommand?       then filter(CLI.visible.map(&.name), current)
      in .local_path?       then [FILES]
      in .remote_path?      then positionals.first?.try { |peer| remote(peer, current) } || [] of String
      in .location?         then location(current)
      in .none?, .text?     then [] of String
      end
    end

    # `cp` arguments: a `PEER:path` completes remotely, anything else offers
    # local files plus `PEER:` prefixes.
    private def location(current : String) : Array(String)
      if target = Copy.remote(current)
        peer, path = target
        return remote(peer, path).map { |entry| "#{peer}:#{entry}" } if PeerStore.load[peer]?
      end
      [FILES] + filter(peer_names.map { |name| "#{name}:" }, current)
    end

    # Lists *peer*'s directory entries matching *partial* over ssh.
    private def remote(peer : String, partial : String) : Array(String)
      return [] of String unless PeerStore.load[peer]?
      cut = partial.rindex('/')
      directory = cut ? partial[0..cut] : ""
      output = IO::Memory.new
      args = SSH.args("-o", "BatchMode=yes", "-o", "ConnectTimeout=#{REMOTE_TIMEOUT}", "--", peer,
        "command ls -1Ap -- #{quote(directory.presence || ".")}")
      status = Process.run("ssh", args, input: :close, output: output, error: :close)
      return [] of String unless status.success?
      filter(output.to_s.lines.map { |entry| directory + entry }, partial)
    rescue File::Error | IO::Error
      [] of String
    end

    private def share_names : Array(String)
      ShareStore.load.shares.keys
    rescue Error | File::Error | IO::Error
      [] of String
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

    private def peer_names : Array(String)
      PeerStore.load.peers.keys
    rescue Error
      [] of String
    end

    private def job_ids : Array(String)
      Array(Job).from_json(Control.request("jobs")).sort_by(&.id).reverse!.map(&.id.to_s)
    rescue Error | JSON::ParseException
      [] of String
    end

    private def filter(candidates : Array(String), prefix : String) : Array(String)
      candidates.select(&.starts_with?(prefix))
    end

    private def quote(text : String) : String
      "'#{text.gsub('\'', %('\\''))}'"
    end
  end
end
