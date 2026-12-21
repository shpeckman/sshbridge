# sshbridge

LAN SSH bridge between your own machines. A small daemon on each machine finds
the others on the local network, pairs them once with a confirmation code, and
keeps a warm OpenSSH connection open so shells, commands and file copies start
instantly. All transport and crypto is OpenSSH; sshbridge only manages keys,
config and connections. It can also share this machine's keyboard, mouse and
touchpad with its peers (see Input sharing).

## Requirements

- Linux x86_64 with systemd, OpenSSH client and server (`sshd` running),
  `rsync`, `curl`
- Crystal >= 1.21 to build from source
- Both machines on the same LAN (UDP broadcast), or both on one
  [Tailscale](https://tailscale.com) tailnet for use away from home
- `wl-clipboard` on Wayland to relay copied images and files (text works
  without it)
- For input sharing: Linux on both machines, read access to
  `/dev/input/event*` and write access to `/dev/uinput` (`sshbridge enable`
  sets both up)
- Optional: [gum](https://github.com/charmbracelet/gum) for nicer terminal
  prompts (sudo and pairing confirmations, `config edit`, the peer password
  of `login`/`reboot`, and picking a peer when several are paired and none
  is named). With gum, `sshbridge` without arguments opens a menu that picks
  a command, its action, options and arguments, prints the command line and
  runs it; a command missing a required argument asks for it instead of
  failing. sudo's password, here and on peers (`login`, `reboot`), is asked
  with gum too. Esc or Ctrl-C cancels (exit 130). Without a terminal, or with
  `SSHBRIDGE_GUM=0`, sshbridge uses plain text prompts, prints help without
  arguments and exits 2 on a missing argument

## Install

```sh
curl -fsSL https://github.com/shpeckman/sshbridge/releases/latest/download/install.sh | sh
sshbridge enable      # sets up this machine
```

The installer downloads the newest release (a static binary), checks its
SHA-256 and installs, through sudo:

- `/usr/local/bin/sshbridge`
- the bash, zsh and fish completions under `/usr/local/share`
- `/usr/local/share/sshbridge/`: the agent plugin and `config.example.yml`

It also writes `~/.config/sshbridge/config.yml` from the example when you
have none; an existing config is never touched. Rerunning it reinstalls.
`SSHBRIDGE_VERSION=X.Y.Z` installs that release, `PREFIX=DIR` another prefix
than `/usr/local`. `sshbridge update` installs newer releases later.

From source (development): `make install` builds with Crystal and installs
the same files; `make dist` builds the static release tarball in an Alpine
container, as the release workflow does for each `vX.Y.Z` tag.

`sshbridge enable` performs every step that is not done yet and prints `ok`,
`done` or `skipped` per step, so rerunning it is safe:

- writes the systemd user service (pointing at this binary) and starts it
- enables and starts the OpenSSH server (`sshd.service` or `ssh.service`)
- opens 22/tcp, 24801/udp (discovery) and 24802/tcp (pairing) on firewalld or
  ufw, when one of them is active
- with `--linger`: keeps the daemon running while you are logged out
- with `auto_update: true` in the config: installs the sudoers rule for
  automatic updates (see Automatic updates)

Steps that need root are listed with their exact commands and run through
`sudo` only after you answer `y`. Without a terminal (a coding agent running
it), sudo asks for your password in a dialog instead (`ksshaskpass` or
another ssh-askpass helper, or `$SUDO_ASKPASS`); entering it is the
confirmation. `update`, `login` and `reboot` use the same dialog for their
sudo password when no terminal is attached.

### Automatic updates

With `auto_update: true` in `config.yml` (then `sshbridge enable` and
`sshbridge restart`), the daemon installs a newer GitHub release by itself:
at start and once a day it looks up the newest release and, once no
background job is active, installs it and restarts. `enable` writes
`/etc/sudoers.d/sshbridge-update`, checked with `visudo`, letting your user
run exactly `/usr/local/bin/sshbridge __install` as root without a password.
That command takes no arguments, downloads the newest release's installer
and runs it, like `sshbridge update`. `enable` refuses when the binary or its
directory is writable by anyone but root. Failures go to the daemon log
(`auto_update failed: ...`). Each machine updates itself; turn it on per
machine. `sshbridge disable` removes the rule.

`sshbridge disable` stops and removes the service and closes 24801/udp and
24802/tcp again. sshd and port 22 stay as they are. To remove sshbridge
afterwards: `sudo rm -rf /usr/local/bin/sshbridge /usr/local/share/sshbridge
/usr/local/share/bash-completion/completions/sshbridge
/usr/local/share/zsh/site-functions/_sshbridge
/usr/local/share/fish/vendor_completions.d/sshbridge.fish` (or `make
uninstall` in a checkout, which runs `disable` first).

## Pairing

On machine A:

```sh
sshbridge pair
```

On machine B, within 120 seconds:

```sh
sshbridge pair a            # A's name as shown in `sshbridge status`, or its IP
```

Both terminals show the same six-digit code (shown as `123 456` in a box). Answer `y` on both if they match.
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
`get` work the same on either route. `sshbridge status --paired` shows the stored
tailnet address.

## Commands

`[PEER]` may be left out: commands then use the only paired peer, or `peer:`
from config.yml when several are paired (otherwise they ask `which peer?`).
A first word that names a paired peer is always taken as PEER; write
`./mainframe` for a file of that name.

| Command | Does |
| --- | --- |
| `sshbridge enable [-l\|--linger] [-i\|--input]` | Sets up service, sshd, firewall (see Install); with `--input` or an `input:` section also input device access (see Input sharing) |
| `sshbridge disable` | Removes the service, closes discovery/pairing ports |
| `sshbridge restart [-f\|--force]` | Checks the config, restarts the service and waits up to 5 s until the daemon answers; on failure prints the last log lines. Refuses while jobs are active unless `--force` |
| `sshbridge update [-f\|--force] [-p\|--plugins]` | Installs the newest GitHub release with the release installer (sudo) when it is newer than this binary, then restarts the service. Only this machine: run it on each peer yourself. With `--plugins` also runs `/usr/local/share/sshbridge/plugin/install.sh` here (Claude Code plugins, peerbox included, and the pi package). Refuses while jobs are active unless `--force` |
| `sshbridge status [-p\|--paired] [--json]` | Daemon uptime, service and sshd state, every discovered or paired peer: route (`lan`, `tailnet` or `offline`), address, link state, latency; a peer's last error appears on a line under it. `--paired` lists paired peers with login, Tailscale address and pairing date |
| `sshbridge pair [PEER\|IP]` | Waits for a request, or pairs with PEER |
| `sshbridge unpair PEER` | Revokes PEER's key and forgets it (run on both sides) |
| `sshbridge connect [PEER]` / `sshbridge PEER` | Interactive shell on PEER, in its copy of the current directory (same path below home) when it has one. Command names win over peer names |
| `sshbridge login [-l] PEER` | Logs your user on PEER into its desktop past the login screen; see [Remote login and reboot](#remote-login-and-reboot). `-l`/`--lock` locks the screen once the session is up |
| `sshbridge reboot [-n] PEER` | Reboots PEER and waits until it answers again (up to 5 minutes); `-n`/`--no-wait` returns once the reboot has started |
| `sshbridge run [-d [--label TEXT] [--json]] [PEER] CMD...` | Runs CMD on PEER in the foreground; exits with CMD's status; allocates a TTY when interactive. `-d`/`--detach` queues it as a background job (no TTY, no stdin; output in the job log) that keeps running on PEER when the connection drops; with `--json` it prints the queued job as JSON. Options after CMD belong to CMD; `--` is optional; `--label TEXT` shows TEXT instead of CMD in job lists and notifications |
| `sshbridge dock [open\|run\|read\|interrupt\|close] [PEER] [DIR \| [-T SECONDS] CMD...]` | Shell on PEER in a kitty window docked below the current one (25% of its height), for watching an agent work; see [Docked shell](#docked-shell). Plain `dock [PEER] [DIR]` opens it, in DIR or else the peer's copy of the current directory |
| `sshbridge cp [-a] [--delete] [-n] [-d\|-w] [--json] SOURCE... DEST` | scp-style copy as a background job: `PEER:PATH` marks the remote side (`:PATH` for the default peer), exactly one side is remote, `PEER:` or `:` alone is PEER's inbox. With one SOURCE and a DEST without trailing `/` that is not an existing directory, DEST is the copy's new name (`cp a.txt :b.txt`). `-n`/`--dry-run` lists what would be copied (and `deleting PATH`) without copying; `--delete` also deletes destination files the source lacks, moving them and overwritten files to `.sshbridge-trash/YYYYMMDD-HHMMSS/` in the destination; on a terminal it follows the job (`-d`/`--detach` returns at once); without one it queues it (`-w`/`--wait` follows). `--json` prints the job (`{"job":…,"queued":…}`), or with `--wait` the finished job once it ends, exiting with its outcome |
| `sshbridge input [status\|switch] [--json] [PEER\|local]` | Shows where keyboard and pointer input goes (default), or sends it to the next machine in the cycle, to PEER or back here (see Input sharing) |
| `sshbridge share [list\|add\|remove\|sync] [--json]` | Keeps a directory in two-way sync with peers; see [Shared directories](#shared-directories) |
| `sshbridge clipboard push\|pull [PEER]` | Copies the files on this machine's clipboard to PEER and puts them on PEER's clipboard (push), or the other way round (pull); waits until done |
| `sshbridge send [PEER] [PATH...] [-t DIR] [-a] [--delete] [-n] [-d\|-w] [--json]` | Copies files/directories to DIR on PEER (default: PEER's inbox); without PATH, the current directory to the same place below PEER's home (`send --delete` mirrors it). `-a`/`--all` includes `.git` and files git ignores; `-n`/`--dry-run` lists what would be copied (and `deleting PATH`) without copying; `--delete` also deletes destination files the source lacks, moving them and overwritten files to `.sshbridge-trash/YYYYMMDD-HHMMSS/` in the destination; follows the job on a terminal, else queues it (`-d`/`--detach`, `-w`/`--wait` force either); `--json` prints the job (`{"job":…,"queued":…}`), or with `--wait` the finished job once it ends, exiting with its outcome |
| `sshbridge get [PEER] [PATH...] [-t DIR] [-a] [--delete] [-n] [-d\|-w] [--json]` | Copies remote PATHs to local DIR (default: local inbox); without PATH, PEER's copy of the current directory into it. `-a`/`--all` includes `.git` and files git ignores; `-n`/`--dry-run` lists what would be copied (and `deleting PATH`) without copying; `--delete` also deletes destination files the source lacks, moving them and overwritten files to `.sshbridge-trash/YYYYMMDD-HHMMSS/` in the destination; follows the job on a terminal, else queues it (`-d`/`--detach`, `-w`/`--wait` force either); `--json` prints the job (`{"job":…,"queued":…}`), or with `--wait` the finished job once it ends, exiting with its outcome |
| `sshbridge jobs [--json]` | Lists running, queued and recent jobs with progress or outcome |
| `sshbridge events [--json]` | Prints the state of peers, jobs, shares and input, then each again whenever it changes, until interrupted. With `--json` one `{"topic": ..., "data": ...}` object per line |
| `sshbridge watch [ID]` | Follows a job (default: the newest active one, else the newest): progress for transfers, live output for `run -d`; exits with the job's outcome. Ctrl-C stops watching, not the job |
| `sshbridge cancel [ID]` | Stops a queued or running job (default on a terminal: the newest active one; without a terminal ID is required) |
| `sshbridge logs [-f] [-n LINES]` | The service log (journalctl); `-f` follows it |
| `sshbridge doctor` | Checks config, key, `~/.ssh/config` include, service, daemon, sshd, firewall, Tailscale, gum (when installed), wl-clipboard (when the clipboard relay is on) and an ssh login to every peer; prints `ok`/`warn`/`FAIL` per check with the fixing command. Exits 1 when a check fails |
| `sshbridge config [show\|check\|edit\|path]` | `show` (default) prints the effective config, `check` validates it, `edit` opens `$VISUAL`/`$EDITOR`, re-opens it while invalid and offers a restart, `path` prints its location |
| `sshbridge completion bash\|zsh\|fish` | Prints the shell completion script (see Shell completion) |
| `sshbridge help [COMMAND]` | Lists commands grouped by topic (Setup, Peers, Remote, Files, Jobs, Input), or COMMAND's usage per action, options and examples; same as `COMMAND --help`. On a color terminal the first line shows status icons: ● per paired peer (green LAN, cyan Tailscale), ○ offline, ⇅N active jobs, ↑ update available, ✗ daemon down |
| `sshbridge version` / `--version` | Prints the version (not listed in help) |
| `sshbridge daemon` | Runs the daemon in the foreground; the service does this (not listed in help) |

Every command takes `-h`/`--help`. Options may come before or after
arguments, except after `run`'s CMD. A mistyped command or peer name gets a
"Did you mean" suggestion. Tables use color on a terminal unless `NO_COLOR`
is set. `--json` prints the daemon's data unformatted for scripts.

Remote paths are relative to the remote home directory; a path in the local
home (`~/x`, expanded by your shell) means the same path in the remote home.
Transfers use
`rsync --archive`, with zstd compression unless the peer is reached over the
LAN, over an ssh connection of their own that is marked as bulk traffic
(DSCP CS1) and stays open 60 s after the last transfer, so they never slow
down interactive sessions or input sharing. They skip `.git` directories and whatever git ignores on the sending side
(`.gitignore`, `.git/info/exclude` and the global excludes file, with git's
negation rules; virtualenvs, caches, build output), as git reports it in each
repository at or below the sources. A source you name is copied even when git
ignores it. Without git on the sending side, rsync reads the `.gitignore`
files itself (no `!` negation). The finished job reports `N ignored by git`;
pass `--all` to copy them too. A directory source ending in `/` copies its
contents; without `/`, the directory itself. Unfinished files wait in a `.sshbridge-partial`
directory next to their destination and resume when the copy is retried or
rerun. A transfer that moves no data for 2 minutes is treated as a dropped
connection. `--to` directories are created when missing.

Example:

```sh
sshbridge send mainframe ~/Pictures/wallpaper.png
sshbridge get mainframe Documents/notes.md -t /tmp -w
sshbridge cp mainframe:Documents/notes.md .
sshbridge cp report.pdf mainframe:
sshbridge cp notes.md mainframe:notes-old.md
sshbridge send -n --delete mainframe    # preview mirroring this directory
sshbridge run mainframe sudo pacman -Syu
sshbridge run -d mainframe make -C ~/src/project
sshbridge watch
```

Exit codes: `0` success, `1` sshbridge error, `2` usage error; foreground
`run` and `connect` exit with ssh's status, `watch` and `--wait` with the
job's (`0` done, the command's or rsync's code when failed, `1` cancelled or
interrupted).

## Coding agents

The `plugin/` directory is a plugin for Claude Code and an extension package
for pi. Both tell the agent at session start which machines
are paired and how they are reached, and keep it from running the commands
that need you at the terminal. Nothing is printed when sshbridge is not
installed or no peer is paired.

Claude Code gets:

- the `sshbridge` skill, so the agent runs commands and copies files on your
  paired machines when you mention them;
- the peers in its system prompt, and a note beside your next prompt when one
  comes, goes or changes route;
- tools `run` (a bash command on a peer) and `copy` (scp-style), each with
  permission rules of its own (`mcp__sshbridge__run`, `mcp__sshbridge__copy`);
- a report when a background job it started ends, which also wakes an idle
  session, so it does not poll;
- live state in the footer: peers and routes, where input goes, active jobs and
  failing shares, with a toast when a peer drops or a share fails. `/bridge`
  opens a pane with the same, plus buttons to cancel jobs and sync shares;
- a guard on sshbridge commands: read-only ones (`status`, `jobs`, `share
  list`, `doctor`, `input status`, `config show`, `logs`, `watch`) run without a
  permission prompt, unless a rule of yours asks; `pair`, `enable`, `disable`,
  `connect`, `config edit` and the internal commands are denied; `reboot`,
  `login`, `update`, `unpair`, `restart --force`, `input switch`, `share remove`
  and `--delete` transfers ask you first;
- `/sshbridge:peers`, which shows peers, routes and jobs without a model turn;
- the `sshbridge:peer` subagent, which does multi-step work on a peer and
  reports back.

It needs Claude Code 2.1.352 or newer; older versions do not load it. Live
state and job reports need a daemon with `sshbridge events`; with an older one
the rest works and a toast asks you to update.

```
/plugin marketplace add shpeckman/sshbridge
/plugin install sshbridge@sshbridge
```

pi gets:

- the peers in its system prompt and their routes in the footer;
- tools `sshbridge_run` (a command on a peer) and `sshbridge_copy` (scp-style
  copy that waits until done);
- remote mode: `/peer NAME` (or `pi --peer NAME`) sends pi's `read`, `write`,
  `edit`, `bash`, `ls`, `find` and `grep` tools, and `!` commands, to NAME;
  paths in your home mean the same place in NAME's home, and `bash` runs in
  NAME's copy of the working directory. `/peer local` ends it; `/peers` lists
  the peers. `grep` needs `rg` on the peer, `find` uses `fd` when it is there.
  A tool another extension already provides (pi-slate's `write` and `edit`,
  say) stays that extension's and is blocked in remote mode, since it would
  act on this machine; the agent uses `bash` or `sshbridge_copy` instead;
- the same `sshbridge` skill and the same guard (`plugin/shared/guard.ts`).

```
pi install /usr/local/share/sshbridge/plugin
```

The package is loaded in place, so each sshbridge release updates it; run
`/reload` in open sessions. To try a checkout, run
`pi -e /path/to/sshbridge/plugin/pi/sshbridge.ts`.

From a shell, `sshbridge update --plugins` (or
`/usr/local/share/sshbridge/plugin/install.sh`) installs the plugin, or
updates it, for each of Claude Code and pi that is installed. Claude Code gets
the newest commit on GitHub with auto-update turned on for the marketplace;
restart its sessions afterwards. Claude Code auto-updates third-party
marketplaces only when asked: after a `/plugin marketplace add`, turn it on
under `/plugin` → Marketplaces, or set `"autoUpdate": true` on the `sshbridge`
entry of `extraKnownMarketplaces` in `~/.claude/settings.json`. Plugin updates
do not touch the `sshbridge` binary; see `sshbridge update`, whose
`--plugins` updates both on the machine it runs on. To try a local
clone, run `claude --plugin-dir /path/to/sshbridge/plugin` for one session;
adding a clone as a marketplace pins its path in your settings.

The marketplace also publishes [peerbox](https://github.com/shpeckman/peerbox),
an inbox shared by Claude Code sessions on your paired machines:

```
/plugin install peerbox@sshbridge
```

`sshbridge context` prints the text both inject: one line per paired
peer, noting a peer whose sshbridge version differs, and a line asking you to
run `sshbridge update` when a newer release exists. The daemon looks up the
newest GitHub release at start and once a day; LAN
beacons carry each daemon's version.

## Shell completion

Completes commands, options, peer names, job ids, share names, local paths
and remote paths (over ssh, 3 s timeout). fish and zsh show a description
next to each candidate: the command's summary, a peer's route (`peer, lan`),
an action's arguments, a job's state and label, a share's path.

The installer (and `make install`) puts the scripts where the shells load them on their own
(`$(PREFIX)/share/bash-completion/completions/sshbridge`,
`$(PREFIX)/share/zsh/site-functions/_sshbridge`,
`$(PREFIX)/share/fish/vendor_completions.d/sshbridge.fish`). Without those
directories on the shell's search path, load it once per shell:

```sh
# bash: ~/.bashrc
source <(sshbridge completion bash)
# zsh: ~/.zshrc (after compinit)
source <(sshbridge completion zsh)
# fish
sshbridge completion fish > ~/.config/fish/completions/sshbridge.fish
```

## Docked shell

`sshbridge dock [PEER]` opens a kitty window docked to the bottom edge of the
window it runs in, logged into PEER, and prints `dock ID: PEER`. Rerunning it
reuses the open dock. It changes into PEER's copy of the current directory
when there is one. `sshbridge dock PEER DIR` changes into DIR instead
(`~/src/app`, or relative to the remote home); it exits 1 when DIR does not
exist, leaving the dock open. The dock keeps focus off itself; click it to type. It
closes with its window, or when its ssh connection ends.

- `dock run [PEER] CMD...` types CMD into the dock, waits for the next prompt
  (`-T`/`--timeout`, default 60 s), prints CMD's output and exits with its
  status. When CMD is still running it prints the screen and exits 124; a
  dock that is still busy refuses new commands (exit 1).
- `dock read [PEER]` prints the dock's screen; `dock interrupt [PEER]` sends
  Ctrl-C; `dock close [PEER]` closes it.
- CMD follows `run`'s rules: one argument is a shell command line, several
  are quoted where needed.

Each kitty window has its own dock per peer. The dock's shell runs with
`PAGER`, `GIT_PAGER`, `SYSTEMD_PAGER` and `MANPAGER` set to `cat`. Commands go
into the peer's shell history.

Requires kitty 0.50 or later with remote control on a socket:

```
allow_remote_control yes
listen_on unix:${XDG_RUNTIME_DIR}/kitty
```

and a peer login shell that emits OSC 133 prompt marks (fish 4 or later, or
kitty shell integration). `sshbridge doctor` checks kitty when run inside it.

## Remote login and reboot

`sshbridge reboot PEER` runs `sudo systemctl reboot` on PEER, asking for your
password there, then waits until PEER answers with a new boot and prints
`mainframe is back (48s)`. It fails after 5 minutes, for example when PEER
waits at boot for a disk passphrase, which ssh cannot reach.

`sshbridge login PEER` gets PEER past its login screen without anyone at it:
it turns on autologin for your user on PEER, restarts the display manager,
waits up to 30 s for your desktop session and turns autologin off again (also
when interrupted), so later boots still stop at the login screen. It prints
`mainframe: logged in (KDE)`. Supported display managers: plasmalogin
(`/etc/plasmalogin.conf`) and sddm (a drop-in in `/etc/sddm.conf.d/`). It
refuses while another user is logged in on PEER's screen, since restarting the
display manager would end that session, and reports success when you already
are. Both need sudo on PEER; the password is read on the terminal, or in a
local dialog without one.

When PEER has a KWallet, `login` asks for your password once, uses it for sudo
and opens the wallet with it the way a password login would (KWallet's PAM
hand-off to `ksecretd`), so apps that keep secrets there, such as `gh` and
Chromium-based browsers, work without an unlock prompt on PEER's screen. The
password goes to PEER over ssh and is not stored. If the wallet stays locked
(wrong password, a KWallet version with another hand-off), it
prints `mainframe: KWallet is still locked; unlock it on mainframe's screen`
and the login still succeeds.

```sh
sshbridge reboot mainframe && sshbridge login --lock mainframe
```

The session starts unlocked unless you pass `--lock`. GNOME Keyring stays
locked, because no password was typed at login. To keep the
peer's sshbridge daemon running at the login screen, enable it with
`sshbridge enable --linger` on the peer.

## Troubleshooting

Start with `sshbridge doctor`; each failed check names the command that fixes
it. When the daemon is down, commands that need it say why (service not
installed, failed, or still starting) and show the last log lines;
`sshbridge logs -f` follows the full log.

## Background jobs

`cp`, `send`, `get` and `run -d` hand the work to the daemon and return at once
with a job id. The daemon:

- starts a job when the peer's connection is up, at most `max_jobs` per peer
  at a time; the rest wait in the queue;
- shows active jobs with progress (percent, rate, ETA; `scanning N files`
  while rsync builds its file list) in `sshbridge status`;
- shows a desktop notification on this machine when a job finishes or fails;
- does not queue the same work twice: submitting a copy or command identical
  to a queued or running job prints `job N already running: ...` (or
  `queued`) and `--wait` follows that job;
- retries a job whose connection dropped; it fails after 3 drops in a row
  without progress (an attempt that moved data or ran for a minute resets the
  count). Transfers resume from their partial files;
- starts `run -d` commands detached on the peer (`setsid`, output in
  `~/.local/state/sshbridge/runs/` there, removed after 7 days), so they keep
  running when the connection drops or the daemon restarts; the daemon
  reattaches and streams the rest of the output. `cancel` stops the command on
  the peer;
- queues jobs that were running when the daemon stopped again on its next
  start;
- keeps the last 50 finished jobs across restarts.

Ctrl-C while `cp`, `send` or `get` follows its job cancels it (exit 130); a
job it only followed because identical work was already queued keeps running.
A transfer of a source that does not exist fails with `PEER:PATH: no such file
or directory`.

Local paths are resolved against the directory `send`/`get` was run from.
Background commands get no terminal or input; run interactive programs in the
foreground.

The remote login shell (e.g. fish) runs CMD. A CMD given as one argument is
passed as a shell command line (`sshbridge run mainframe 'echo $HOME | wc'`);
several arguments are quoted so each reaches the remote program unchanged
(`sshbridge run mainframe bash -c 'echo $HOME'`), except that `~`, `~/...`
and paths in the local home (your shell's expansion of `~`) become the same
paths in the remote home: `sshbridge run mainframe ls ~/src` lists
mainframe's `~/src`. `dock run` follows the same rules.

## Configuration

Optional `~/.config/sshbridge/config.yml` (the installer writes it with
every setting commented out; `/usr/local/share/sshbridge/config.example.yml`
keeps a copy):

```yaml
name: laptop            # peer name, default: hostname (lowercase, a-z 0-9 -)
discovery_port: 24801   # UDP
pair_port: 24802        # TCP
announce_interval: 5    # seconds; peers go offline after 3 missed beacons
ssh_port: 22            # port of this machine's sshd, announced to peers
inbox: Downloads        # default send/get directory, relative to home
peer: mainframe         # peer used when a command names none (default: the only paired peer)
max_jobs: 2             # background jobs running at once per peer
auto_update: false      # install new releases by themselves (see Automatic updates)
clipboard: true         # mirror the clipboard to connected peers
notifications: true     # mirror desktop notifications to connected peers
input:                  # share keyboard and pointer (see Input sharing); omit to turn off
  hotkey: ctrl+alt+space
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

With `wl-clipboard` installed on both machines, copied images (up to 32 MiB,
PNG when offered) are relayed too. Copied files (a `text/uri-list`, as
Dolphin copies them) are not sent on every copy; `sshbridge clipboard push
PEER` copies them to `~/.cache/sshbridge/clipboard/<id>/` on PEER as a
background job and then puts them on PEER's clipboard, so a paste in Dolphin
there pastes real files. `sshbridge clipboard pull PEER` does the same in the
other direction. A file set already pushed is not copied again until a file
changes. The receiving machine keeps the newest 3 sets in its cache.
Input sharing runs pull and push on every input switch. A cut in the file manager is copied, not moved.

## Input sharing

sshbridge can share this machine's keyboard, mouse and touchpad with its
peers, like deskflow. A hotkey (default Ctrl+Alt+Space) moves input along
the cycle this machine → each target peer → this machine. Raw evdev events go
over a dedicated ssh connection, marked as low-latency traffic (DSCP EF), to
`sshbridge input-sink` on the peer, which replays them through virtual uinput
devices, so touchpads keep their libinput gestures and taps. Capture runs in a
process of its own (`sshbridge __input`), so the daemon's transfers and shares
never delay input; the daemon restarts it when it ends. Events keep their original timing on peers running Linux 6.5
or later; on older kernels network bursts make touchpad motion stutter. On every switch, files on the clipboard of the machine
input leaves are pulled from it and pushed to the machine it enters
(`clipboard push|pull`; needs `wl-clipboard` on both and `clipboard: true`).

Turn it on with an `input:` section in `~/.config/sshbridge/config.yml` on
the machine whose devices you share (`input: {}` takes the defaults), then
run `sshbridge enable` there and `sshbridge enable --input` on every peer that
receives input: it installs `/etc/udev/rules.d/70-sshbridge-input.rules` and
`/etc/modules-load.d/sshbridge-input.conf` (uinput) and adds you to the
`input` group. Log out and back in so the membership applies, then run
`sshbridge restart`; `sshbridge doctor` reports what is missing. Stop
deskflow (or any other input sharing) first: both grab the same devices.

```yaml
input:
  hotkey: ctrl+alt+space   # modifiers (ctrl, alt, shift, super) + one key
  targets: [mainframe]     # peers in the cycle, default: every paired peer
  devices: [Touchpad]      # name substrings, default: every keyboard, mouse and touchpad
  ignore: [poltergeist]    # name substrings that are never shared (this is the default)
  scale: {mainframe: 1.5}  # pointer speed factor per peer, > 0
```

Hotkey keys are physical US-layout keys: a–z, 0–9, f1–f12, space, tab,
enter, esc, backspace, grave, minus, equal, leftbrace, rightbrace, semicolon,
apostrophe, backslash, comma, dot, slash, capslock, scrolllock, pause,
insert, delete, home, end, pageup, pagedown, up, down, left, right. `scale`
defaults to the peer's screen width divided by this machine's (logical
pixels, all monitors side by side). Devices plugged in later are picked up
within 2 s; touchscreens and tablets are never captured.

Devices that match `ignore` always act on this machine. By default those are
the virtual ones of [poltergeist](https://github.com/asekii-org/poltergeist),
with which an agent drives this desktop: while your input is on a peer, it
works here without your keyboard and mouse in the way.

A switch waits until every key, button and finger is up (at most 1 s, then
held keys are released on the side losing input). While a peer has input,
this machine sees none of it. Keyboards and touchpads stay grabbed while
input is here too and are replayed through a virtual device, so a gesture or
scroll that spans a switch never leaves stale touches behind. Connections to all targets stay open and
reconnect after 5 s, doubling up to 1 min; when the active peer's connection
drops, input returns here and a desktop notification says so. The peer
releases everything after 3 s without data, and its virtual devices disappear
with the connection. Both machines need the same sshbridge version.

`sshbridge input switch` waits until the peer's connection is ready and
prints `input goes to NAME`; `sshbridge input --json` prints `active`,
`pending`, `hotkey`, `targets`, `devices` and `links`.

Coming from the separate peerinput tool: on each machine run
`peerinput disable` and `sudo rm /usr/local/bin/peerinput`, move its
settings from `~/.config/peerinput/config.yml` under `input:`, then run
`sshbridge enable`.

## Shared directories

A shared directory (a share) stays in two-way sync between this machine and
the peers it is shared with. Each machine keeps its own full copy, so
editors, compilers and git work at local disk speed, also while a peer is
offline; changes made meanwhile sync once the link is back.

```sh
sshbridge share add ~/src/proj mainframe   # appears on mainframe as ~/Shared/proj
cd ~/src/proj && sshbridge share add       # same, with every paired peer
```

The share is named after the directory (lowercase; set it with `-n NAME`).
The peer takes it into `~/Shared/NAME`, creating that directory, and shows a
desktop notification; `share add` prints the path per peer. A peer that is
not reached gets the share on the next sync. When the peer already has a
share with that name, it keeps its own directory: to use another directory
than `~/Shared/NAME`, run `share add -n NAME DIR LAPTOP` on the peer first.
Adding a directory that is already shared adds peers to it. A share's
directory may not lie inside another share.

| Command | Does |
| --- | --- |
| `sshbridge share [list] [--json]` | Lists shares with each peer's state (`waiting`, `syncing`, `synced`, `offline`, `failed`), the last sync and conflict copies |
| `sshbridge share add [-n NAME] [-m] [DIR] [PEER...]` | Shares DIR (default: the current directory) with PEERs (default: every paired peer). `-m`/`--manual`: changes here do not trigger a sync; they sync on `share sync` or when the peer syncs |
| `sshbridge share remove [NAME] [PEER...]` | Stops sharing NAME (default: the share holding the current directory) with PEERs (default: all); the files stay |
| `sshbridge share sync [NAME] [PEER]` | Syncs NAME now (default: the share holding the current directory, else every share) and prints the outcome per peer (`N sent, N received, N moved to trash`); exit 1 when one failed |

How it syncs:

- Live shares sync about a second after files change (inotify), when the
  peer's link comes up and every 5 minutes.
- `.git` directories never sync: each machine keeps its own repository and
  you commit, pull and push as usual. Files that a `.gitignore` or a
  `.sshbridgeignore` (same syntax) excludes stay local too. Empty directories
  do not sync.
- A file changed on one side is copied to the other. When both sides changed
  it with different content, the newer version keeps the name on both
  machines and the older one is kept next to it as
  `NAME.conflict-MACHINE-YYYYMMDD-HHMMSS.EXT` (MACHINE held that version);
  the daemon shows a desktop notification.
- A file deleted on one side is moved to `.sshbridge-trash/<time>/` on the
  other, as are files that a sync overwrites; trash older than 30 days is
  removed.
- Only paired peers take part; both machines need an sshbridge with shares.
  Watching large trees needs enough inotify watches; the daemon log says
  `raise fs.inotify.max_user_watches` when they run out.

## Files

| Path | Contents |
| --- | --- |
| `~/.ssh/sshbridge_ed25519` | Client key used for peers |
| `~/.ssh/authorized_keys` | One line per peer, tagged `sshbridge:<name>` |
| `~/.ssh/config` | Gets `Include ~/.config/sshbridge/ssh_config` on first pairing |
| `/usr/local/bin/sshbridge` | The binary |
| `/usr/local/share/sshbridge/` | Agent plugin and `config.example.yml` |
| `~/.config/sshbridge/config.yml` | Configuration |
| `/etc/sudoers.d/sshbridge-update` | Passwordless `sshbridge __install` for `auto_update` |
| `~/.config/sshbridge/peers.json` | Paired peers |
| `~/.config/sshbridge/ssh_config` | Generated `Host` blocks (regenerated; do not edit) |
| `~/.config/sshbridge/known_hosts` | Pinned host keys of peers |
| `$XDG_RUNTIME_DIR/sshbridge/` | Control socket and connection sockets |
| `~/.local/state/sshbridge/jobs.json` | Active and recent jobs (`$XDG_STATE_HOME` if set) |
| `~/.local/state/sshbridge/jobs/<id>.log` | Output and errors of a job |
| `~/.config/sshbridge/shares.json` | Shared directories |
| `~/.local/state/sshbridge/shares/<name>/<peer>.json` | State of each share's last sync with a peer |

## Security

- Pairing exchanges keys only after both users confirm the same code; the code
  is derived from both sides' keys, so a machine in the middle shows a
  different code.
- Peer keys only log in from the peer's /24 subnet or the tailnet range
  (100.64.0.0/10), without agent or X11 forwarding. The subnet follows the
  peer's last seen address: the daemon rewrites the entry when it starts and
  when a beacon shows the peer at a new address, so a beacon can move the
  allowed /24 but a login still needs the peer's private key. Host keys are pinned; changed host keys are refused.
- Discovery beacons only update the address of an already paired peer; the
  pinned host key still has to match.
- Everything runs as your user; nothing listens except sshd, discovery and the
  short pairing window.
- `auto_update` lets your user run one command as root without a password:
  `sshbridge __install`, which installs the newest release from GitHub's
  release pages (checksummed, like `install.sh`). It accepts no arguments, and
  `enable` only installs the rule for a binary that only root can write.
