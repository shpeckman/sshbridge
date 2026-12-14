module SSHBridge
  # :nodoc:
  #
  # Asks git on a transfer's sending side which paths below the sources it
  # ignores (.gitignore, .git/info/exclude, the global excludes file, with
  # git's own negation and precedence) and writes them as rsync exclude
  # patterns anchored at the transfer root.
  module Ignored
    extend self

    # Exit status of `SCRIPT` when the sending side has no git.
    NO_GIT = 3

    # Prints, per git work tree at or below each source, the anchor of that
    # tree in the transfer followed by its ignored paths, each NUL-terminated,
    # and an empty entry closing the group. Arguments: the sources.
    SCRIPT = <<-'SH'
      command -v git >/dev/null 2>&1 || exit 3
      ignored() {
        printf '%s\0' "$2"
        git -C "$1" ls-files -z --others --ignored --exclude-standard --directory 2>/dev/null
        printf '\0'
      }
      for src; do
        case $src in
          . | */.) dir=$src base=/ ;;
          */) dir=${src%/} base=/ ;;
          *) dir=$src base=/${src##*/}/ ;;
        esac
        [ -d "${dir:-/}" ] || continue
        git -C "${dir:-/}" rev-parse 2>/dev/null && ignored "${dir:-/}" "$base"
        find "${dir:-/}" -name .git -prune -print 2>/dev/null | while IFS= read -r git; do
          repo=${git%/.git}
          [ "$repo" = "$dir" ] && continue
          ignored "$repo" "$base${repo#"$dir"/}/"
        done
      done
      exit 0
      SH

    # Characters that make rsync treat a pattern as a wildcard pattern, in
    # which a backslash escapes them.
    WILDCARDS = /[*?\[]/

    # The sending side could not be asked; *code* is ssh's exit status.
    class Failed < Error
      getter code : Int32

      def initialize(@code : Int32, message : String)
        super(message)
      end
    end

    # Writes *job*'s exclude patterns NUL-separated to *path*, records their
    # number as `Job#skipped` and returns *path*, or nil when the sending side
    # has no git (rsync then reads the .gitignore files itself).
    def write(job : Job, path : Path) : Path?
      patterns = list(job) || return
      job.skipped = patterns.size
      File.open(path, "w", 0o600) { |file| patterns.each { |pattern| file << pattern << '\0' } }
      path
    end

    # Returns the patterns, or nil without git on the sending side.
    def list(job : Job) : Array(String)?
      argv = command(job)
      output = IO::Memory.new
      error = IO::Memory.new
      status = Process.run(argv.first, argv[1..], output: output, error: error)
      return if status.exit_code == NO_GIT
      unless status.success?
        raise Failed.new(status.exit_code, error.to_s.lines.find(&.presence).try(&.strip) || "cannot list ignored files on #{job.peer}")
      end
      parse(output.to_s)
    end

    # Turns `SCRIPT` output into anchored patterns; a source git ignores as a
    # whole (`./`) is sent anyway, since it was named explicitly.
    def parse(output : String) : Array(String)
      patterns = [] of String
      base = nil
      output.split('\0').each do |entry|
        if base.nil?
          base = entry.presence
        elsif entry.empty?
          base = nil
        elsif entry != "./"
          patterns << escape(base + entry)
        end
      end
      patterns
    end

    private def command(job : Job) : Array(String)
      script = ["sh", "-c", SCRIPT, "sshbridge"] + job.paths
      return script if job.kind.send?
      ["ssh"] + SSH.args("-T", "-o", "BatchMode=yes", "--", job.peer, script.join(' ') { |word| SSH.quote(word) })
    end

    private def escape(pattern : String) : String
      return pattern unless pattern.matches?(WILDCARDS)
      pattern.gsub(/[*?\[\\]/) { |char| "\\#{char}" }
    end
  end
end
