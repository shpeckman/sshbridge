require "base64"
require "openssl"
require "socket"

module SSHBridge
  # :nodoc:
  #
  # Power and session control of a peer: reboot it and wait for it, or log the
  # caller into its graphical desktop past the login screen.
  module Machine
    extend self

    REBOOT_TIMEOUT = 5.minutes
    PROBE_EVERY    = 2.seconds
    PROBE_OPTIONS  = %w(-o BatchMode=yes -o ConnectTimeout=3 -o ConnectionAttempts=1 -o ControlPath=none)
    BOOT_ID        = "cat /proc/sys/kernel/random/boot_id"

    # KWallet's PAM key: PBKDF2-HMAC-SHA512 over the login password with the
    # wallet's salt file, as pam_kwallet5 derives it.
    WALLET_SALT       = ".local/share/kwalletd/kdewallet.salt"
    WALLET_ITERATIONS = 50_000
    WALLET_KEY_SIZE   =     56
    KSECRETD          = "/usr/bin/ksecretd"

    # sudo on a peer, past shell functions and aliases named `sudo` (in fish
    # and POSIX shells) that could add options such as `-A`.
    private SUDO = %w(command sudo)

    # Root script for `login`; run as `sudo sh -c LOGIN_SCRIPT sh PEER LOCK
    # WALLET`. Turns on autologin for the sudo user for one start of the display
    # manager, restarts it, waits for the session and turns autologin off again
    # (also when interrupted). Supports plasmalogin and sddm. With WALLET=1 it
    # reads a line `key:HEX` from stdin and opens KWallet with that key through
    # `sshbridge __wallet`, the way pam_kwallet5 does at a password login.
    LOGIN_SCRIPT = <<-'SH'
      set -u
      peer=$1 lock=$2 wallet=$3
      user=${SUDO_USER:?must run through sudo}
      key=
      if [ "$wallet" = 1 ]; then
        while IFS= read -r line; do
          case $line in key:*) key=${line#key:}; break ;; esac
        done
      fi
      fail() { echo "sshbridge: $*" >&2; exit 1; }
      prop() { loginctl show-session "$1" -p "$2" --value 2>/dev/null; }
      graphical() {
        for id in $(loginctl list-sessions --no-legend | awk '{print $1}'); do
          [ "$(prop "$id" Class)" = user ] || continue
          [ "$(prop "$id" State)" = closing ] && continue
          case $(prop "$id" Type) in x11|wayland) echo "$(prop "$id" Name) $id" ;; esac
        done
      }
      mine() { graphical | awk -v u="$user" '$1 == u {print $2; exit}'; }

      dm=$(basename "$(readlink -f /etc/systemd/system/display-manager.service 2>/dev/null)" .service)
      case $dm in
        plasmalogin) conf=/etc/plasmalogin.conf backup=/etc/plasmalogin.conf.sshbridge ;;
        sddm) conf=/etc/sddm.conf.d/zz-sshbridge-login.conf backup= ;;
        "") fail "$peer has no display manager" ;;
        *) fail "$peer runs $dm; login supports plasmalogin and sddm" ;;
      esac
      created=
      restore() {
        if [ -n "$backup" ] && [ -e "$backup" ]; then mv -f "$backup" "$conf"
        elif [ -z "$backup" ] || [ -n "$created" ]; then rm -f "$conf"
        fi
      }
      restore

      if id=$(mine) && [ -n "$id" ]; then
        echo "$peer: $user is already logged in"
        exit 0
      fi
      other=$(graphical | awk '{print $1; exit}')
      [ -z "$other" ] || fail "$other is logged in on $peer's screen; restarting $dm would end that session"

      session=
      for dir in /usr/share/wayland-sessions /usr/share/xsessions; do
        [ -n "$session" ] && break
        if [ -e "$dir/plasma.desktop" ]; then session=plasma; break; fi
        for file in "$dir"/*.desktop; do
          [ -e "$file" ] && { session=$(basename "$file" .desktop); break; }
        done
      done
      [ -n "$session" ] || fail "$peer has no desktop session installed"

      trap restore EXIT
      trap 'exit 1' HUP INT TERM
      if [ -n "$backup" ]; then
        if [ -e "$conf" ]; then cp -p "$conf" "$backup"; else created=1; : > "$conf"; fi
        awk -v u="$user" -v s="$session" '
          /^\[/ { if (sec && !has) print "Session=" s
                  sec = ($0 == "[Autologin]"); has = 0
                  if (sec) { found = 1; print; print "User=" u; next } }
          sec && /^User=/ { next }
          sec && /^Session=/ { has = 1 }
          { print }
          END { if (sec && !has) print "Session=" s
                if (!found) { print "[Autologin]"; print "User=" u; print "Session=" s } }' "$conf" > "$conf.new"
        cat "$conf.new" > "$conf" && rm -f "$conf.new"
      else
        mkdir -p "${conf%/*}"
        printf '[Autologin]\nUser=%s\nSession=%s\n' "$user" "$session" > "$conf"
      fi

      systemctl restart display-manager || fail "could not restart $dm"
      i=0
      until id=$(mine) && [ -n "$id" ]; do
        i=$((i + 1))
        [ "$i" -le 30 ] || fail "no session for $user on $peer after 30 s; see: journalctl -u $dm"
        sleep 1
      done

      home=$(getent passwd "$user" | cut -d: -f6)
      if [ -e "$home/.local/share/kwalletd/kdewallet.salt" ]; then
        run=/run/user/$(id -u "$user")
        as_user() { runuser -u "$user" -- env XDG_RUNTIME_DIR="$run" DBUS_SESSION_BUS_ADDRESS="unix:path=$run/bus" "$@"; }
        owned() { as_user busctl --user list --no-legend 2>/dev/null | grep -q '^org.freedesktop.secrets '; }
        unlocked() {
          [ "$(as_user busctl --user --timeout=5 get-property org.freedesktop.secrets \
            /org/freedesktop/secrets/collection/kdewallet org.freedesktop.Secret.Collection Locked 2>/dev/null)" = "b false" ]
        }
        unlock() {
          [ -n "$key" ] || return 1
          i=0
          until as_user systemctl --user show-environment 2>/dev/null | grep -qx "XDG_SESSION_ID=$id"; do
            i=$((i + 1)); [ "$i" -le 30 ] || return 1; sleep 1
          done
          as_user systemctl --user stop sshbridge-wallet 2>/dev/null
          pkill -u "$user" -x ksecretd
          i=0
          while pgrep -u "$user" -x ksecretd > /dev/null; do
            i=$((i + 1)); [ "$i" -le 25 ] || return 1; sleep 0.2
          done
          file=$run/sshbridge-wallet.key
          (umask 077; printf %s "$key" > "$file") && chown "$user" "$file" || return 1
          bin=$(command -v sshbridge || echo /usr/local/bin/sshbridge)
          as_user systemd-run --user --quiet --collect --unit=sshbridge-wallet "$bin" __wallet "$file" || { rm -f "$file"; return 1; }
          i=0
          until owned; do
            i=$((i + 1)); [ "$i" -le 50 ] || return 1; sleep 0.2
          done
          unlocked
        }
        unlock || echo "$peer: KWallet is still locked; unlock it on $peer's screen" >&2
      fi

      [ "$lock" = 0 ] || loginctl lock-session "$id"
      desktop=$(prop "$id" Desktop)
      echo "$peer: logged in (${desktop:-$(prop "$id" Type)})$([ "$lock" = 0 ] || echo ', locked')"
      SH

    # Reboots *peer* through sudo and, unless *wait* is false, blocks until it
    # answers with a new boot id.
    def reboot(peer : String, wait : Bool) : Nil
      before = boot_id(peer) || raise Error.new("#{peer} is not reachable")
      status = sudo(peer, ["systemctl", "reboot"])
      raise Error.new("reboot of #{peer} failed (exit #{status})") unless status.in?(0, 255)
      return puts "#{peer} is rebooting" unless wait
      STDERR.puts "#{peer} is rebooting; waiting for it to come back"
      started = Time.instant
      until (id = boot_id(peer)) && id != before
        elapsed = Time.instant - started
        raise Error.new("#{peer} is not back after #{REBOOT_TIMEOUT.total_minutes.to_i} minutes; it may wait at boot for a disk passphrase") if elapsed > REBOOT_TIMEOUT
        sleep PROBE_EVERY
      end
      puts "#{peer} is back (#{(Time.instant - started).total_seconds.round.to_i}s)"
    end

    # Logs the peer's own user into *peer*'s desktop; exits with the remote
    # script's status. When *peer* has a KWallet and a terminal is attached, it
    # asks for the password once, for sudo and to open the wallet.
    def login(peer : String, lock : Bool) : NoReturn
      command = ["sh", "-c", LOGIN_SCRIPT, "sh", peer, lock ? "1" : "0"]
      if (salt = wallet_salt(peer)) && (password = ask_password(peer))
        key = OpenSSL::PKCS5.pbkdf2_hmac(password, salt, WALLET_ITERATIONS, OpenSSL::Algorithm::SHA512, WALLET_KEY_SIZE)
        exit sudo(peer, command << "1", "#{password}\n#{password}\nkey:#{key.hexstring}\n")
      end
      exit sudo(peer, command << "0")
    end

    # Starts ksecretd with the key in *key_file* (deleted once read) and the
    # user manager's environment queued on a pipe and a socket, as
    # pam_kwallet5 hands them over, so it opens the wallet without a prompt.
    # Runs as the desktop user in a systemd user unit; replaces the process.
    def open_wallet(key_file : String) : NoReturn
      key = File.read(key_file).hexbytes
      File.delete(key_file)
      env = session_environment
      socket_path = "#{key_file}.socket"
      File.delete?(socket_path)
      server = UNIXServer.new(socket_path)
      reader, writer = IO.pipe(read_blocking: true)
      writer.write(key)
      writer.close
      UNIXSocket.open(socket_path) { |client| env.each { |name, value| client << name << '=' << value << '\n' } }
      File.delete(socket_path)
      Socket.set_blocking(server.fd, true)
      reader.close_on_exec = false
      server.close_on_exec = false
      env["PAM_KWALLET5_LOGIN"] = socket_path
      Process.exec(KSECRETD, ["--pam-login", reader.fd.to_s, server.fd.to_s], env: env)
    end

    private def session_environment : Hash(String, String)
      output = IO::Memory.new
      Process.run("systemctl", ["--user", "show-environment"], output: output, error: :close)
      output.to_s.each_line.compact_map { |line|
        name, _, value = line.partition('=')
        {name, value} unless value.empty? || value.starts_with?("$'")
      }.to_h
    end

    private def wallet_salt(peer : String) : Bytes?
      output = IO::Memory.new
      status = Process.run("ssh", SSH.args("-T", "--", peer, "base64 -w0 #{WALLET_SALT}"), output: output, error: :close)
      Base64.decode(output.to_s.strip) if status.success? && !output.empty?
    end

    # Reads the password on the terminal, or in a dialog without one; nil
    # when neither is available.
    private def ask_password(peer : String, purpose = "sudo and KWallet") : String?
      unless Prompt.terminal?
        return Askpass.ask("sshbridge: password on #{peer} (#{purpose})").try { |password| password.presence || raise Error.new("no password given") }
      end
      Prompt.password("password on #{peer} (#{purpose})").presence || raise Error.new("no password given")
    end

    # Runs *command* as root on *peer*. With *stdin* (the password line,
    # then the command's input), runs `sudo -S`; otherwise sudo prompts on a
    # terminal, or without one the password comes from a local dialog.
    private def sudo(peer : String, command : Array(String), stdin : String? = nil) : Int32
      if stdin.nil? && (!Prompt.terminal? || (Prompt.gum? && !passwordless?(peer)))
        stdin = ask_password(peer, "sudo").try { |password| "#{password}\n" }
      end
      if stdin
        words = SUDO + %w(-S -p).push("").concat(command)
        return Process.run("ssh", SSH.args("-T", "--", peer, SSH.command(words)),
          input: IO::Memory.new(stdin), output: :inherit, error: :inherit).exit_code
      end
      tty = Prompt.terminal?
      words = SUDO + (tty ? command : ["-n"].concat(command))
      Process.run("ssh", SSH.args(tty ? "-t" : "-T", "--", peer, SSH.command(words)),
        input: tty ? Process::Redirect::Inherit : Process::Redirect::Close, output: :inherit, error: :inherit).exit_code
    end

    # Whether sudo on *peer* runs without asking for a password.
    private def passwordless?(peer : String) : Bool
      Process.run("ssh", SSH.args("-T", "--", peer, SSH.command(SUDO + %w(-n true))), output: :close, error: :close).success?
    end

    private def boot_id(peer : String) : String?
      output = IO::Memory.new
      status = Process.run("ssh", SSH.args(PROBE_OPTIONS + ["--", peer, BOOT_ID]), output: output, error: :close)
      status.success? ? output.to_s.strip.presence : nil
    end
  end
end
