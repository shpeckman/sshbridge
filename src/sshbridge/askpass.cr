module SSHBridge
  # :nodoc:
  #
  # Graphical password prompts for sudo when no terminal is attached, as when
  # a coding agent runs sshbridge. Without a terminal sudo runs
  # `$SUDO_ASKPASS` by itself, so pointing that at a helper such as
  # ksshaskpass covers sudo in child processes like `make install` too.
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
      return true unless needed?
      path = helper || return false
      ENV["SUDO_ASKPASS"] = path
      true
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
