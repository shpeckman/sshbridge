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

    # Root script for `login`; run as `sudo sh -c LOGIN_SCRIPT sh PEER LOCK`.
    # Turns on autologin for the sudo user for one start of the display
    # manager, restarts it, waits for the session and turns autologin off again
    # (also when interrupted). Supports plasmalogin and sddm.
    LOGIN_SCRIPT = <<-'SH'
      set -u
      peer=$1 lock=$2
      user=${SUDO_USER:?must run through sudo}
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
    # script's status.
    def login(peer : String, lock : Bool) : NoReturn
      exit sudo(peer, ["sh", "-c", LOGIN_SCRIPT, "sh", peer, lock ? "1" : "0"])
    end

    # Runs *command* as root on *peer*; sudo prompts on a terminal and fails
    # instead of prompting without one.
    private def sudo(peer : String, command : Array(String)) : Int32
      tty = STDIN.tty? && STDOUT.tty?
      words = ["sudo"].concat(tty ? command : ["-n"].concat(command))
      Process.run("ssh", SSH.args(tty ? "-t" : "-T", "--", peer, SSH.command(words)),
        input: :inherit, output: :inherit, error: :inherit).exit_code
    end

    private def boot_id(peer : String) : String?
      output = IO::Memory.new
      status = Process.run("ssh", SSH.args(PROBE_OPTIONS + ["--", peer, BOOT_ID]), output: output, error: :close)
      status.success? ? output.to_s.strip.presence : nil
    end
  end
end
