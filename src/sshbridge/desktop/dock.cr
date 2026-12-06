require "json"

module SSHBridge
  # :nodoc:
  #
  # `sshbridge dock`: a kitty window docked below the caller's window, holding
  # an ssh shell on a peer that the caller types commands into while the user
  # watches. Talks to kitty through `kitten @` and reads command boundaries and
  # exit statuses from the OSC 133 prompt marks the peer's shell emits.
  module Dock
    extend self

    EDGE         = "bottom"
    SIZE         = "25%"
    VAR          = "sshbridge_dock"
    OWNER        = "sshbridge_owner"
    PROMPT_MARK  = "\e]133;A"
    POLL         = 100.milliseconds
    READY_WAIT   = 20.seconds
    TIMEOUT_EXIT = 124
    PAGERS       = %w(PAGER=cat GIT_PAGER=cat SYSTEMD_PAGER=cat MANPAGER=cat)

    # State of a dock window, from `kitten @ ls`.
    record Window, id : Int64, at_prompt : Bool, exit_status : Int32

    # Opens the dock for *peer*, or reuses the open one, and waits for its
    # first prompt. With *dir*, changes into it there; a missing *dir* raises
    # unless not *required*. Returns the kitty window id.
    def open(peer : String, dir : String? = nil, required : Bool = true) : Int64
      id = find(peer).try(&.id) || launch(peer)
      if dir && execute(peer, SSH.command(["cd", dir], bare: true), READY_WAIT) != 0 && required
        raise Error.new("cannot change to #{SSH.word(dir, bare: true)} on #{peer}")
      end
      id
    end

    private def launch(peer : String) : Int64
      shell = "env #{PAGERS.join(' ')} \"$SHELL\" -l"
      args = ["launch", "--type=window-dock", "--dock-edge=#{EDGE}", "--dock-size=#{SIZE}",
              "--keep-focus", "--next-to=id:#{owner}", "--title=sshbridge: #{peer}",
              "--var=#{VAR}=#{peer}", "--var=#{OWNER}=#{owner}", "ssh"]
      id = kitten(args.concat(SSH.args("-t", "--", peer, shell))).strip.to_i64
      wait_ready(peer, id)
      id
    end

    # Types *words* into the dock, waits up to *timeout* for the next prompt
    # and prints the command's output. Returns its exit status, or
    # `TIMEOUT_EXIT` after printing the screen when it is still running.
    def run(peer : String, words : Array(String), timeout : Time::Span) : Int32
      execute(peer, SSH.command(words, bare: true), timeout)
    end

    private def execute(peer : String, command : String, timeout : Time::Span) : Int32
      window = fetch(peer)
      unless window.at_prompt
        raise Error.new("a command is still running in the dock: sshbridge dock read #{peer}, or: sshbridge dock interrupt #{peer}")
      end
      marks = prompt_marks(window.id)
      send(window.id, command)
      deadline = Time.instant + timeout
      busy = false
      loop do
        sleep POLL
        current = find(peer) || raise Error.new("the dock for #{peer} closed (connection lost?): sshbridge dock #{peer}")
        if current.at_prompt
          break if busy || prompt_marks(current.id) > marks
        else
          busy = true
        end
        if Time.instant > deadline
          print text(window.id, "screen")
          STDERR.puts "sshbridge: still running after #{timeout.total_seconds.to_i} s: sshbridge dock read #{peer}, or: sshbridge dock interrupt #{peer}"
          return TIMEOUT_EXIT
        end
      end
      print text(window.id, "last_cmd_output")
      fetch(peer).exit_status
    end

    # Returns the text on the dock's screen.
    def read(peer : String) : String
      text(fetch(peer).id, "screen")
    end

    # Sends Ctrl-C to the dock.
    def interrupt(peer : String) : Nil
      send(fetch(peer).id, "\u0003", enter: false)
    end

    def close(peer : String) : Nil
      kitten("close-window", "--match=id:#{fetch(peer).id}")
    end

    # Returns the kitty remote-control address, or nil outside kitty or when
    # kitty does not listen on a socket.
    def socket : String?
      if address = ENV["KITTY_LISTEN_ON"]?.presence
        return address
      end
      runtime = ENV["XDG_RUNTIME_DIR"]?.presence
      pid = ENV["KITTY_PID"]?.presence
      return unless runtime && pid
      path = Path[runtime, "kitty-#{pid}"]
      "unix:#{path}" if File.exists?(path)
    end

    private def wait_ready(peer : String, id : Int64) : Nil
      deadline = Time.instant + READY_WAIT
      until (window = find(peer)) && window.at_prompt && prompt_marks(id) > 0
        raise Error.new("the dock for #{peer} closed before its shell started: see the ssh error by running: sshbridge connect #{peer}") unless window
        if Time.instant > deadline
          raise Error.new("no prompt from #{peer}'s shell after #{READY_WAIT.total_seconds.to_i} s; dock commands need a shell that emits prompt marks (fish 4 or later, or kitty shell integration)")
        end
        sleep POLL
      end
    end

    private def fetch(peer : String) : Window
      find(peer) || raise Error.new("no dock for #{peer}: sshbridge dock #{peer}")
    end

    private def find(peer : String) : Window?
      output = kitten("ls", "--match=#{match(peer)}", allow_failure: true)
      return if output.empty?
      JSON.parse(output).as_a.each do |os_window|
        os_window["tabs"].as_a.each do |tab|
          tab["windows"].as_a.each do |window|
            vars = window["user_vars"].as_h
            next unless vars[VAR]?.try(&.as_s) == peer && vars[OWNER]?.try(&.as_s) == owner
            return Window.new(window["id"].as_i64, window["at_prompt"].as_bool, window["last_cmd_exit_status"].as_i)
          end
        end
      end
    end

    private def match(peer : String) : String
      "var:#{VAR}=^#{Regex.escape(peer)}$ and var:#{OWNER}=^#{owner}$"
    end

    private def prompt_marks(id : Int64) : Int32
      text(id, "all", ansi: true).scan(PROMPT_MARK).size
    end

    private def text(id : Int64, extent : String, ansi : Bool = false) : String
      args = ["get-text", "--match=id:#{id}", "--extent=#{extent}"]
      args << "--ansi" if ansi
      kitten(args)
    end

    private def send(id : Int64, text : String, enter : Bool = true) : Nil
      kitten(["send-text", "--match=id:#{id}", "--stdin", "--bracketed-paste=auto"], input: text)
      kitten(["send-text", "--match=id:#{id}", "--stdin"], input: "\r") if enter
    end

    private def owner : String
      ENV["KITTY_WINDOW_ID"]?.presence || raise Error.new("not running inside a kitty window; dock needs kitty 0.50 or later")
    end

    private def kitten(*args : String, allow_failure : Bool = false) : String
      kitten(args.to_a, allow_failure: allow_failure)
    end

    private def kitten(args : Array(String), input : String? = nil, allow_failure : Bool = false) : String
      address = socket || raise Error.new("kitty remote control is off: add 'allow_remote_control yes' and 'listen_on unix:${XDG_RUNTIME_DIR}/kitty' to kitty.conf, then restart kitty")
      output = IO::Memory.new
      error = IO::Memory.new
      stdin = input ? IO::Memory.new(input) : Process::Redirect::Close
      status = begin
        Process.run("kitten", ["@", "--to", address].concat(args), input: stdin, output: output, error: error)
      rescue ex : File::NotFoundError
        raise Error.new("kitten not found: dock needs kitty 0.50 or later on PATH")
      end
      return output.to_s if status.success?
      return "" if allow_failure
      raise Error.new("kitten @ #{args.first}: #{error.to_s.strip.lines.first? || "exit #{status.exit_code}"}")
    end
  end
end
