# sshbridge — agent notes

CLI + systemd user daemon that pairs the user's own machines (LAN, or Tailscale when apart) and manages
OpenSSH keys, config and persistent connections between them. Optionally
shares one machine's keyboard, mouse and touchpad with its peers (input sharing).

## Install / invoke

- Install: `curl -fsSL https://github.com/shpeckman/sshbridge/releases/latest/download/install.sh | sh`
  (Linux x86_64; static binary to `/usr/local/bin/sshbridge`, bash, zsh and
  fish completions under `/usr/local/share`, agent plugin and
  `config.example.yml` in `/usr/local/share/sshbridge`, via sudo;
  `~/.config/sshbridge/config.yml` from the example when missing).
  `SSHBRIDGE_VERSION=X.Y.Z` pins a release. From a source checkout:
  `make install` installs the same files.
- Set up: `sshbridge enable [--linger] [--input]` writes and starts the systemd user
  service, enables sshd and opens firewall ports. With `--input` or an
  `input:` section in the config it also installs a udev rule for
  `/dev/uinput` and adds the user to the `input` group (log out and back in,
  then `sshbridge restart`). Root steps prompt `y/N` and
  use sudo; without a terminal sudo asks for the password in a dialog on the
  user's screen (ksshaskpass or another ssh-askpass helper) instead, and
  without a helper root steps are skipped. Rerunning is safe. Undo: `sshbridge disable`.
- Update to the newest version: `sshbridge update` (runs the newest GitHub
  release's `install.sh` when it is newer, sudo, restart; prints
  `sshbridge X is up to date` or `Updated sshbridge X -> Y`; without a TTY the
  sudo password comes from a dialog). Needs `curl`.
  It updates this machine only; update a peer by running it there.
  `auto_update: true` in config.yml makes the daemon install new releases
  by itself (at start and daily, once no job is active, then it restarts)
  through a passwordless sudoers rule for `sshbridge __install`
  (`/etc/sudoers.d/sshbridge-update`) that `sshbridge enable` installs and
  `disable` removes; failures appear in `sshbridge logs` as
  `auto_update failed: ...`.
  `--plugins` (`-p`) also runs `/usr/local/share/sshbridge/plugin/install.sh` here (Claude Code plugins
  from the `sshbridge` marketplace, peerbox included, and the pi package); prints `Plugins updated (...)`, exit 1 when it failed. Restart
  agent sessions or `/reload-plugins` afterwards.
- Restart after config changes: `sshbridge restart`. `restart` and `update`
  refuse while background jobs are active; pass `--force` to interrupt them.
  `restart` exits 1 with log lines if the daemon does not answer within 5 s.
  Logs: `sshbridge logs [-n LINES] [-f]`.
- Diagnose: `sshbridge doctor` — one line per check (`ok`/`warn`/`FAIL`) with
  the fixing command; exit 1 when any check fails.
- Help: `sshbridge help COMMAND` or `sshbridge COMMAND --help`.
- Requires `ssh`, `ssh-keygen`, `rsync` on both machines and `sshd` running on
  any machine that should be reachable.

## Agent plugin

`plugin/` is a Claude Code plugin and a pi package (`plugin/package.json`).
Claude Code (2.1.352+, `engines` in plugin.json): a mod, `plugin/claude/hooks/`
(`register.tsx` wires it, `bridge.ts` holds state and job tracking, `tools.ts`
the tools), skill `sshbridge` (`plugin/skills/sshbridge/SKILL.md`), skill `peers`
(`/sshbridge:peers`; the mod answers it without a turn) and subagent
`sshbridge:peer` (`plugin/agents/peer.md`). The mod:
- adds `sshbridge context` to the system prompt (section `sshbridge:peers`);
  later changes arrive as context beside the next prompt;
- registers `mcp__sshbridge__run` (`peer`, `command` for bash, `directory`,
  `timeout` ≤ 600 s, `background`) and `mcp__sshbridge__copy` (`sources`,
  `destination`, `all`, `delete`, `dry_run`, `background`) once a peer is paired;
- follows `sshbridge events --json` in interactive sessions for the footer, the
  `/bridge` pane and toasts, and submits a prompt when a job the session
  started (by tool or in Bash) ends, unless Bash watched it to its end;
- guards sshbridge commands in Bash, Monitor and `run` at `tool.check`.

`plugin/shared/guard.ts` holds the guard's rules for the mod and pi: a new rule
is one entry in `RULES`. It judges commands a shell would run, so quoted text
does not count. Atoms must be read in the file that makes them, and functions
taking `$` across files must be declarations, or the mod does not load.
Check with `claude plugin validate plugin` and `claude plugin test plugin`; try
it with `claude --plugin-dir plugin`.

pi: extension `plugin/pi/sshbridge.ts` (context in the
system prompt section `sshbridge`, footer status, tools `sshbridge_run` and
`sshbridge_copy`, `/peer NAME|local` and `--peer NAME` remote mode overriding
read/write/edit/bash/ls/find/grep (those another extension provides stay
its own and are blocked in remote mode) and `!` commands, `/peers`, the shared guard
on bash) plus the `sshbridge` skill. `sshbridge context` prints one line per paired peer
(`- NAME: USER@ADDRESS, ROUTE`, plus `, runs sshbridge X (this machine Y)` when
the peer's LAN beacon reports another version) or nothing, and
`sshbridge X is installed; Y is available. Tell the user to run: sshbridge update`
when the daemon's daily check of the GitHub releases found a newer
release (stored in `~/.local/state/sshbridge/latest`). The update needs sudo
here; the user types the password in a dialog, so ask before running it. Claude Code installs it from the
repository marketplace (`.claude-plugin/marketplace.json`, plugin
`sshbridge@sshbridge`). `/usr/local/share/sshbridge/plugin/install.sh` (`plugin/install.sh` in a checkout) installs or updates it
non-interactively for each of Claude Code and pi that is installed
(exit 2 on arguments, exit 3 when neither is found). Claude
Code (needs python3): from GitHub, with `"autoUpdate": true` on the `sshbridge` marketplace in
`~/.claude/settings.json`; restart sessions afterwards. pi: `pi install` of
the installed `plugin/` directory, loaded in place so releases update it;
`/reload` in open sessions. Test a checkout with
`pi -e plugin/pi/sshbridge.ts`. With auto-update on, Claude Code
updates its plugins in the background and loads them on the next launch or
`/reload-plugins`; it never updates the `sshbridge` binary.
The marketplace also lists `peerbox@sshbridge` (source: GitHub
`shpeckman/peerbox`), which depends on `sshbridge@sshbridge`. Do not add a
local clone as a marketplace; use `claude --plugin-dir <clone>/plugin`.

## Commands an agent can use non-interactively

- PEER is optional on `connect`, `run`, `dock`, `send`, `get`, `cp` (`:PATH`)
  and `clipboard`: it defaults to the only paired peer, or `peer:` in
  config.yml (else `sshbridge: which peer? A, B`). Agents should still name
  PEER, so commands keep working once another machine is paired. A first
  word naming a paired peer is always PEER.
- `sshbridge status --json` — daemon state and peers (`.peers[].route` is
  `lan`, `tailnet` or `offline`); exits 1 with `sshbridge: daemon not ...`
  and the reason when the daemon is down. Without `--json`: a table.
- `sshbridge status --paired [--json]` — paired peers (`peers` is a hidden
  alias).
- `sshbridge run PEER CMD...` — preferred way to execute on another machine;
  exit status is the remote command's (255 = ssh failure). No TTY when stdin or
  stdout is not a terminal. Options after CMD go to CMD; `--` is optional.
- `sshbridge cp SOURCE... PEER:DIR`, `sshbridge cp PEER:PATH... DEST` —
  scp syntax for `send`/`get`; `PEER:` alone is the inbox. Arguments with a
  `/` before the first `:` are local.
- `sshbridge clipboard push PEER` copies the files on the local clipboard to
  `~/.cache/sshbridge/clipboard/<id>/` on PEER and puts them on PEER's
  clipboard; `clipboard pull PEER` has PEER do that towards this machine.
  Both block until done; push prints `N file(s) on PEER's clipboard`,
  `the clipboard holds no files` or `the clipboard's files are already on
  PEER`. Needs `wl-clipboard` on both machines and `clipboard: true`.
- `sshbridge share [list] [--json]` — shared directories (two-way sync).
  JSON: array of `name`, `path`, `live`, `peers[]` (`peer`, `state`
  `waiting|syncing|synced|offline|failed`, `synced_at`, `last`, `error`,
  `conflicts`). `share add [-n NAME] [-m] DIR PEER...` shares DIR; each peer
  takes it into `~/Shared/NAME` (or keeps its own share with that NAME) and
  `share add` prints `PEER: PATH` per peer, or `PEER: not reached (...)`
  when the peer gets it on the next sync.
  `share sync [NAME] [PEER]` syncs now and prints `PEER: N sent, N received,
  N moved to trash[, N conflict(s)]` per peer, exit 1 when one failed.
  `share remove [NAME] [PEER...]` stops sharing; files stay. Without NAME
  they act on the share holding the current directory (`sync` outside any
  share: every share, lines `NAME with PEER: ...`); `share add` without DIR
  shares the current directory, without PEER with every paired peer.
- `sshbridge send PEER PATH... [-t DIR] [-a] [--delete] [-n] [-d|-w] [--json]`, `sshbridge get PEER PATH... [-t DIR] [-a] [--delete] [-n] [-d|-w] [--json]`
  — rsync as a daemon job; remote paths relative to the remote home, local
  paths relative to the caller's directory. Without PATH, `send` copies the
  current directory to the same place below the peer's home and `get`
  fetches the peer's copy of it (exit 2 outside home). Without a terminal and
  without `--wait` they print
  `job N queued: ...` and exit 0 immediately (on a terminal they follow the
  job unless `-d`/`--detach`); use `--wait` (or
  `sshbridge watch N`) to block until done and get the outcome as exit status.
  `--json` (also on `cp` and `run -d`) prints `{"job":{...},"queued":BOOL}`
  instead (`job.id`, `job.state`); with `--wait` it prints the finished job
  object once it ends and exits with its outcome.
- Transfers skip `.git` and whatever git ignores on the sending side
  (`.gitignore`, `.git/info/exclude`, global excludes, `!` negation); a
  named source is copied even when ignored; done jobs end their detail with
  `, N ignored by git (-a includes them)`. `-a`/`--all` (also on `cp`)
  copies them. Without git there, rsync reads `.gitignore` (no negation).
- `cp SOURCE PEER:NAME` (one source, DEST without trailing `/`, not an
  existing directory) copies to that name, like scp; `cp a b PEER:DIR` and
  `send -t DIR` always copy into DIR. A directory source ending in `/` copies
  its contents.
- `-n`/`--dry-run` on `cp`, `send`, `get` runs rsync here without the daemon
  and prints each path it would copy, `deleting PATH` for deletions, then
  `N ignored by git ...` on stderr; exits with rsync's status. Not with
  `--json` (exit 2).
- `--delete` deletes destination files the source lacks; deleted and
  overwritten files move to `.sshbridge-trash/YYYYMMDD-HHMMSS/` in the
  destination (not cleaned up). Ignored files and `.git` there are kept.
  `send --delete` without PATH mirrors the current directory; preview with `-n`.
- A missing source fails the job with `PEER:PATH: no such file or directory`
  (get) or `sshbridge: PATH: no such file or directory` (send). Ctrl-C while
  following a transfer cancels it (exit 130) unless it was a reused job.
- Transfers compress (zstd) only when the peer is not reached over the LAN.
  Running jobs show `scanning N files` while rsync builds its file list.
- Submitting work identical to an active job prints
  `job N already running: ...` (or `queued`) instead of a second job.
- `sshbridge run -d [--label TEXT] [--json] PEER -- CMD...` — background command; no stdin/TTY.
  `--label` shows TEXT instead of CMD in job lists and notifications. It
  runs detached on the peer and survives connection drops and daemon restarts.
  Output: `~/.local/state/sshbridge/jobs/N.log`.
- `sshbridge events [--json]` — follows the daemon until interrupted; do not run
  it in the foreground. JSON lines `{"topic":T,"data":D}`: every topic first,
  then a topic again whenever it changed. `peers` (paired: `name`, `address`,
  `route` absent while offline, `error`, `version`), `jobs` (active or ended in
  the last 5 minutes: `id`, `kind`, `peer`, `state`, `label`, `percent`,
  `exit_code`, `outcome` once ended, `log`), `shares` (as `share --json`),
  `input` (as `input --json`, or null when off). Exits 1 when the daemon stops.
  A new topic is one entry in `Daemon#events`.
- `sshbridge jobs [--json]`, `sshbridge watch [N]` (exit 0 done, the
  failure's exit code or 1), `sshbridge cancel [N]`. Without N, `watch`
  picks the newest active job, else the newest job; `cancel` needs N without
  a terminal (exit 2). Pass N when other jobs may run.
- `sshbridge dock PEER [DIR]` — opens (or reuses) a kitty window docked below
  the caller's window (`$KITTY_WINDOW_ID`), logged into PEER, so the user can
  watch, and changes into DIR when given (exit 1 when DIR does not exist),
  else into the peer's copy of the current directory when it exists;
  prints `dock ID: PEER`. `sshbridge dock run [-T SECONDS] PEER CMD...`
  types CMD there, waits for the prompt (default 60 s), prints its output and
  exits with its status; 124 = still running (screen printed). `dock read
  PEER` prints the screen, `dock interrupt PEER` sends Ctrl-C, `dock close
  PEER` closes it. A busy dock refuses `run` with exit 1. Needs kitty ≥ 0.50
  with `allow_remote_control yes` and `listen_on unix:${XDG_RUNTIME_DIR}/kitty`,
  and a peer shell emitting OSC 133 marks (fish ≥ 4). Avoid full-screen
  programs in the dock; pagers are set to `cat`.
- `sshbridge input [status] [--json]` — where input goes. JSON keys: `active`
  (`local` or a peer), `pending`, `hotkey`, `targets` (the cycle, starting
  with `local`), `devices[]` (`name`, `kind` `keyboard|pointer|touchpad`,
  `path`), `links[]` (`peer`, `state` `connecting|ready|closed`, `scale`).
- `sshbridge input switch [PEER|local]` — sends input to the next machine in
  the cycle, PEER or back here; waits for the link and for keys to be
  released, prints `input goes to NAME`. It takes the keyboard away from
  this machine: only switch when the user asks.
- `sshbridge config show|check|path` — effective config, validation (exit 1
  when invalid), file location. `config edit` is interactive.
- Plain `ssh PEER`, `scp`, `rsync -e ssh` also work after pairing, because
  `~/.ssh/config` includes the generated config.

## Interactive only

- With `gum` on PATH and a terminal on stdin and stdout, prompts use gum
  (`SSHBRIDGE_GUM=0` keeps plain text prompts); Ctrl-C in one exits 130.
  There, `sshbridge` without arguments opens a menu of commands, and a
  command missing a required argument asks for it; sudo passwords (local and
  on peers) are asked with gum. Without a terminal
  (agents) nothing changes: bare `sshbridge` prints help, a missing argument
  exits 2.
  On a terminal, a command missing PEER with several peers paired and no
  `peer:` lets the user pick one; without a terminal it still fails with
  `which peer? ...`.
- `sshbridge enable` / `disable` ask before running sudo commands (y/N on a
  terminal, the sudo password dialog without one).
- `sshbridge pair [PEER|IP]` needs the daemon running and a human on both machines to compare a
  six-digit code and type `y`. Do not automate it.
- `sshbridge connect PEER` (or `sshbridge PEER`) opens a shell, in the peer's
  copy of the current directory when it exists.
- `sshbridge reboot [-n] PEER` reboots PEER through sudo (password prompt on
  PEER) and waits until it is back, printing `PEER is back (Ns)`; exit 1 when
  it is unreachable before or not back after 5 minutes (e.g. a disk
  passphrase prompt). `-n` returns once the reboot starts.
- `sshbridge login [-l] PEER` logs the user into PEER's desktop past the login
  screen (one-time autologin via plasmalogin or sddm, through sudo), prints
  `PEER: logged in (DESKTOP)`; exit 1 when another user is on PEER's screen,
  the display manager is unsupported or no session appears within 30 s.
  `-l` locks the screen afterwards. Ask the user before running either: they
  restart PEER or its display manager. Without a terminal the password is asked in
  a dialog on this machine's screen and sent to sudo on PEER over ssh. When PEER has a KWallet,
  `login` asks for the password once (for sudo and to open the wallet) and
  prints `PEER: KWallet is still locked; unlock it on PEER's screen` to stderr
  when it could not open it (wrong password, KWallet change);
  the login still succeeds.
- `sshbridge config edit` opens an editor and asks before restarting.

## Gotchas

- Peer names are lowercase hostnames (`Mainframe` → `mainframe`) unless
  `name:` is set in `~/.config/sshbridge/config.yml`.
- `pair PEER` by name only works while the daemon sees PEER's beacons; otherwise
  pass the IP.
- `unpair` only revokes on the machine where it runs; run it on both.
- Host key changes on a peer (reinstall) make ssh refuse it: `unpair` and
  `pair` again.
- Firewall must allow 22/tcp, 24801/udp, 24802/tcp.
- `~/.config/sshbridge/ssh_config` is regenerated by the daemon; edits are lost.
- With the daemon stopped, commands still work but without connection reuse.
- `peer: NAME` in config.yml sets the default peer when several are paired.
- Port forwards, clipboard and notification relay are configured in
  `~/.config/sshbridge/config.yml` (`forwards`, `clipboard`, `notifications`;
  see README) and apply after `sshbridge restart`. Forwards bind 127.0.0.1.
- Clipboard/notification relay mirrors everything while a link is connected;
  never place secrets on the clipboard expecting them to stay local. Copied
  images (≤ 32 MiB) are relayed when `wl-clipboard` is installed on both
  machines (`sshbridge doctor` warns when it is missing); copied files only
  move with `sshbridge clipboard push|pull`. A peer on an older sshbridge
  rejects image and file events; text still works.
- Input sharing is on when config.yml has an `input:` section (`input: {}`
  for defaults; keys `hotkey` default `ctrl+alt+space`, `targets` default
  every paired peer, `devices` name substrings, `ignore` name substrings
  never captured (default `[poltergeist]`, whose virtual devices always act on
  this machine, also while a peer has input), `scale` peer → factor > 0;
  see README) on the machine whose devices are shared, after
  `sshbridge restart`. Receiving peers need `sshbridge enable --input`.
  Both machines need the same sshbridge version. Receiving peers on Linux
  older than 6.5 lose touchpad motion when Wi-Fi delivers events in bursts. Keyboards and
  touchpads are always grabbed (replayed locally through a virtual device);
  pointers only while a peer has input. Capture runs in a process of its own
  (`sshbridge __input`), which the daemon restarts when it ends. Stop deskflow or similar tools first;
  `doctor` warns when one runs. When the active peer drops, input returns
  local with a desktop notification. Each switch also runs
  `clipboard pull`/`push` for copied files.
- Shares: live shares sync about 1 s after a change, when the link comes up
  and every 5 minutes; `-m` shares sync only on `share sync` or when the peer
  syncs. `.git`, `.gitignore`d and `.sshbridgeignore`d files and empty
  directories never sync; each machine keeps its own git repository. Both
  sides changed a file: the newer keeps the name, the older becomes
  `NAME.conflict-MACHINE-YYYYMMDD-HHMMSS.EXT` on both machines. Deleted and
  overwritten files go to `.sshbridge-trash/<time>/` in the share (kept 30
  days). Shares may not overlap. Out of inotify watches: daemon log says
  `raise fs.inotify.max_user_watches`.
- `sshbridge relay`, `sshbridge context`, `sshbridge input-sink`, `sshbridge __share`, `sshbridge __input`, `sshbridge __update`, `sshbridge __install`, `sshbridge __plugins`, `sshbridge __wallet` and `sshbridge __complete` are
  internal (peers, the agent plugin and shell completion
  call them); do not invoke them.
- A peer named like a command (`status`, `logs`, ...) cannot use the
  `sshbridge PEER` shortcut; use `sshbridge connect PEER`.
- Off the LAN, peers are reached over Tailscale only if both had Tailscale up
  when they paired; otherwise re-pair. `status` shows the address in use.

- `run` with one CMD argument passes it as a command line to the remote
  login shell (fish on CachyOS by default); with several arguments each is
  quoted and reaches the program unchanged, so `run PEER bash -c 'a; b'` works.
  Exception: `~`, `~/...` and paths in the local home become the peer's home
  (`run PEER ls ~/src` lists the peer's `~/src`); the same holds for `dock`,
  `dock run`, `get` paths and `send -t`.
- A job's error column shows the first stderr line; full output is in its log.
- Background jobs retry on connection loss and fail after 3 drops in a row
  without progress; `run -d` reattaches to the still-running command.
  Unfinished files sit in `.sshbridge-partial/` in the destination directory.

## Errors

All sshbridge errors print `sshbridge: <message>` to stderr and exit 1; usage
errors (unknown command or option, wrong argument count) exit 2 and print the
command's usage line. Unknown commands and peer names add
`Did you mean '<name>'?`. Daemon-down errors name the cause and the next
command (`sshbridge enable`, `sshbridge restart` or `sshbridge logs`).

Input sharing errors: `sshbridge: daemon: input sharing is off; add 'input: {}' to
CONFIG and run: sshbridge restart`, `sshbridge: input: unknown target 'X';
targets: ...`, `sshbridge: input: cannot reach PEER: REASON`, and in the
daemon log `cannot open /dev/uinput (permission denied); run: sshbridge
enable --input` or `PEER runs another sshbridge input version`.
