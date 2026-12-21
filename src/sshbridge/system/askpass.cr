module SSHBridge
  # :nodoc:
  #
  # Password prompts for sudo outside sudo's own: a dialog when no terminal
  # is attached, as when a coding agent runs sshbridge, or a gum prompt on a
  # gum terminal. `#prepare` points `$SUDO_ASKPASS` at the helper; `#sudo` and
  # the release installer then call `sudo -A`, since sudo 1.9 ignores
  # `$SUDO_ASKPASS` without it.
  module Askpass
    extend self

    HELPERS = %w(
      /usr/bin/ksshaskpass
      /usr/libexec/openssh/ssh-askpass
      /usr/lib/ssh/ssh-askpass
      /usr/bin/ssh-askpass
      /usr/bin/lxqt-openssh-askpass
      /usr/libexec/openssh/gnome-ssh-askpass
      /usr/lib/openssh/gnome-ssh-askpass
    )

    # Environment variable that carries a password from `#feed` to its script.
    PASSWORD = "SSHBRIDGE_SUDO_PASSWORD"

    # Environment variable that tells the release installer to use
    # `$SUDO_ASKPASS` on a terminal too.
    TERMINAL = "SSHBRIDGE_ASKPASS"

    # Whether a password has to come from a dialog: no terminal on stdin.
    def needed? : Bool
      !STDIN.tty?
    end

    # The helper program, or nil without a display or a helper;
    # `$SUDO_ASKPASS` wins when set.
    def helper : String?
      return unless ENV["WAYLAND_DISPLAY"]? || ENV["DISPLAY"]?
      ([ENV["SUDO_ASKPASS"]?].compact + HELPERS).find { |path| File::Info.executable?(path) }
    end

    # Without a terminal, points sudo in this process's children at the
    # helper; returns false when sudo cannot ask for a password at all.
    # On a gum terminal, points it at a script that asks with gum instead.
    def prepare : Bool
      return true if ENV.has_key?(PASSWORD)
      return gum || true unless needed?
      path = helper || return false
      ENV["SUDO_ASKPASS"] = path
      true
    end

    # Returns the sudo command: `sudo -A` once `#prepare` or `#feed` set
    # `$SUDO_ASKPASS` without a terminal, or `#prepare` chose gum; else plain
    # `sudo`.
    def sudo : Array(String)
      (needed? || ENV.has_key?(TERMINAL)) && ENV.has_key?("SUDO_ASKPASS") ? ["sudo", "-A"] : ["sudo"]
    end

    # Points sudo at a script asking with gum on the terminal; false off a
    # gum terminal.
    private def gum : Bool
      return false unless Prompt.gum? && (path = Prompt.executable)
      script = Paths.runtime_dir / "askpass-gum"
      Dir.mkdir_p(script.parent)
      File.write(script, <<-SH, perm: 0o700)
        #!/bin/sh
        exec #{Process.quote(path)} input --password --width=#{Prompt::WIDTH} --prompt="${1:-Password: }" </dev/tty 2>/dev/tty
        SH
      ENV["SUDO_ASKPASS"] = script.to_s
      ENV[TERMINAL] = "1"
      true
    end

    # Points sudo in this process's children at *password*, which a peer
    # sent over ssh, through an askpass script that prints it.
    def feed(password : String) : Nil
      script = Paths.runtime_dir / "askpass"
      Dir.mkdir_p(script.parent)
      File.write(script, %(#!/bin/sh\nprintf '%s\\n' "$#{PASSWORD}"\n), perm: 0o700)
      ENV[PASSWORD] = password
      ENV["SUDO_ASKPASS"] = script.to_s
    end

    # Asks for a password in a dialog showing *prompt*; nil without a helper.
    # Raises when the user cancels.
    def ask(prompt : String) : String?
      path = helper || return
      output = IO::Memory.new
      status = Process.run(path, [prompt], output: output, error: :close)
      raise Error.new("password dialog canceled") unless status.success?
      output.to_s.chomp
    end
  end
end
