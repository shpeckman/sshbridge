# sshbridge

LAN SSH bridge between your own machines. A small daemon on each machine finds
the others on the local network, pairs them once with a confirmation code, and
keeps a warm OpenSSH connection open so shells, commands and file copies start
instantly. All transport and crypto is OpenSSH; sshbridge only manages keys,
config and connections.

## Requirements

- Linux with systemd, OpenSSH client and server (`sshd` running), `rsync`
- Crystal >= 1.21 to build
- Both machines on the same LAN (UDP broadcast), or both on one
  [Tailscale](https://tailscale.com) tailnet for use away from home

## Install

```sh
make install          # builds and installs /usr/local/bin/sshbridge (sudo)
sshbridge enable      # sets up this machine
```

`sshbridge enable` performs every step that is not done yet and prints `ok`,
`done` or `skipped` per step, so rerunning it is safe:

- writes the systemd user service (pointing at this binary) and starts it
- enables and starts the OpenSSH server (`sshd.service` or `ssh.service`)
- opens 22/tcp, 24801/udp (discovery) and 24802/tcp (pairing) on firewalld or
  ufw, when one of them is active
- with `--linger`: keeps the daemon running while you are logged out

Steps that need root are listed with their exact commands and run through
`sudo` only after you answer `y`.

`sshbridge disable` stops and removes the service and closes 24801/udp and
24802/tcp again. sshd and port 22 stay as they are. `make uninstall` runs
`disable` and removes the binary.

## Pairing

On machine A:

```sh
sshbridge pair
```

On machine B, within 120 seconds:

```sh
sshbridge pair a            # A's name as shown in `sshbridge status`, or its IP
```

Both terminals show the same six-digit code. Answer `y` on both if they match.
Afterwards each side can `ssh <name>` the other, with or without sshbridge.

## Away from the LAN (Tailscale)

Install Tailscale on both machines and log both into the same account:

```sh
sudo systemctl enable --now tailscaled && sudo tailscale up
```

Pairing records each side's tailnet address (`tailscale ip -4`). Machines that
were paired before Tailscale was up must pair again. To pair while apart, pass
the other machine's tailnet IP: `sshbridge pair 100.x.y.z`.

The daemon then routes each peer automatically: over the LAN while the peer's
beacons arrive, over the tailnet otherwise. `ssh <name>`, `run`, `send` and
`get` work the same on either route. `sshbridge peers` shows the stored
tailnet address.

## Commands

| Command | Does |
| --- | --- |
| `sshbridge enable [--linger]` | Sets up service, sshd, firewall (see Install) |
| `sshbridge disable` | Removes the service, closes discovery/pairing ports |
| `sshbridge restart` | Restarts the service, e.g. after config changes |
| `sshbridge update` | Pulls the checkout it was built from, rebuilds and installs (sudo) if the version changed, then restarts the service. On a peer: `ssh -t <peer> sshbridge update` |
| `sshbridge status` | Daemon uptime, service and sshd state, every discovered or paired peer: current address, reachability, link state, latency, last error |
| `sshbridge peers` | Paired peers with login and pairing date |
| `sshbridge pair [PEER\|IP]` | Waits for a request, or pairs with PEER |
| `sshbridge unpair PEER` | Revokes PEER's key and forgets it (run on both sides) |
| `sshbridge connect PEER` | Interactive shell on PEER |
| `sshbridge run PEER [--] CMD...` | Runs CMD on PEER; exits with CMD's status; allocates a TTY when interactive |
| `sshbridge send PEER PATH... [--to DIR]` | Copies files/directories to DIR on PEER (default: PEER's inbox) |
| `sshbridge get PEER PATH... [--to DIR]` | Copies remote PATHs to local DIR (default: local inbox) |
| `sshbridge daemon` | Runs the daemon in the foreground |
| `sshbridge version` / `help` | |

Remote paths are relative to the remote home directory. Transfers use
`rsync --archive --partial`, so interrupted copies resume when rerun.
`--to` directories are created when missing.

Example:

```sh
sshbridge send mainframe ~/Pictures/wallpaper.png
sshbridge get mainframe Documents/notes.md --to /tmp
sshbridge run mainframe -- sudo pacman -Syu
sshbridge run mainframe df -h
```

Exit codes: `0` success, `1` sshbridge error, `2` usage error; `run`, `send`,
`get` and `connect` exit with ssh's/rsync's status.

## Configuration

Optional `~/.config/sshbridge/config.yml`:

```yaml
name: laptop            # peer name, default: hostname (lowercase, a-z 0-9 -)
discovery_port: 24801   # UDP
pair_port: 24802        # TCP
announce_interval: 5    # seconds; peers go offline after 3 missed beacons
ssh_port: 22            # port of this machine's sshd, announced to peers
inbox: Downloads        # default send/get directory, relative to home
clipboard: true         # mirror the clipboard to connected peers
notifications: true     # mirror desktop notifications to connected peers
forwards:               # port forwards, kept up with the peer's connection
  - {peer: mainframe, port: 11434}                     # local: this machine's :11434 -> mainframe:11434
  - {peer: mainframe, port: 8888, to: 8080}            # local: :8888 -> mainframe:8080
  - {peer: mainframe, kind: remote, port: 3000}        # remote: mainframe's :3000 -> this machine's :3000
  - {peer: mainframe, kind: socks, port: 1080}         # SOCKS proxy on :1080 through mainframe
```

Restart the daemon after changes: `sshbridge restart`.

## Port forwards

Each entry in `forwards` rides on the peer's persistent connection, comes up
whenever the link is connected (LAN or tailnet) and is listed by
`sshbridge status`. Listening ports bind to 127.0.0.1 only. `kind` is
`local` (default), `remote` or `socks`; `to` defaults to `port`. A port
that is already taken is skipped with a warning in the daemon log; the other
forwards still come up.

## Clipboard and notification relay

While a peer's link is connected, every text copied on one machine lands on
the other's clipboard, and desktop notifications show up on the other machine
labelled with the sending machine's name. Both need a KDE Plasma session
(Klipper and the session D-Bus). Clipboard text over 512 KiB is not relayed.
Turn either off with `clipboard: false` or `notifications: false`.

## Files

| Path | Contents |
| --- | --- |
| `~/.ssh/sshbridge_ed25519` | Client key used for peers |
| `~/.ssh/authorized_keys` | One line per peer, tagged `sshbridge:<name>` |
| `~/.ssh/config` | Gets `Include ~/.config/sshbridge/ssh_config` on first pairing |
| `~/.config/sshbridge/peers.json` | Paired peers |
| `~/.config/sshbridge/ssh_config` | Generated `Host` blocks (regenerated; do not edit) |
| `~/.config/sshbridge/known_hosts` | Pinned host keys of peers |
| `$XDG_RUNTIME_DIR/sshbridge/` | Control socket and connection sockets |

## Security

- Pairing exchanges keys only after both users confirm the same code; the code
  is derived from both sides' keys, so a machine in the middle shows a
  different code.
- Peer keys only log in from the peer's /24 subnet or the tailnet range
  (100.64.0.0/10), without agent or X11 forwarding. Host keys are pinned; changed host keys are refused.
- Discovery beacons only update the address of an already paired peer; the
  pinned host key still has to match.
- Everything runs as your user; nothing listens except sshd, discovery and the
  short pairing window.
