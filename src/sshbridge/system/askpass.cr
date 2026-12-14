module SSHBridge
  # :nodoc:
  #
  # Graphical password prompts for sudo when no terminal is attached, as when
  # a coding agent runs sshbridge. Without a terminal sudo runs
  # `$SUDO_ASKPASS` by itself, so pointing that at a helper such as
  # ksshaskpass covers sudo in child processes like the release installer too.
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
    def prepare : Bool
      return true if !needed? || ENV.has_key?(PASSWORD)
      path = helper || return false
      ENV["SUDO_ASKPASS"] = path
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
