# peerinput — agent notes

CLI + systemd user daemon that sends this machine's keyboard, touchpad and
mouse to an sshbridge peer (deskflow replacement). Hotkey (default
`ctrl+alt+space`) cycles local → peers → local. User tool, not an agent plugin.

## Install / invoke

- `make install` (sudo, `/usr/local/bin/peerinput`) on every machine that
  sends or receives input; the receiver must have `peerinput` in the login
  shell's PATH because the sender runs `peerinput sink` there over ssh.
- `peerinput enable` installs `/etc/udev/rules.d/70-peerinput.rules`
  (`/dev/uinput` mode 0660 group input), `/etc/modules-load.d/peerinput.conf`,
  adds the user to `input`, writes and starts `peerinput.service`. Root steps
  ask `y/N` and need a terminal; rerunning is safe. After a new group
  membership: log out/in, then `peerinput restart`. Undo: `peerinput disable`.
- Requires sshbridge pairing (`~/.config/sshbridge/peers.json`,
  `~/.config/sshbridge/ssh_config`); the link uses its own ssh connection
  (`-tt`, `ControlPath=none`, BatchMode).

## Commands an agent can use

- `peerinput status [--json]` — JSON keys `active` (`local` or peer),
  `pending` (target waiting for keys to be released, or null), `hotkey`,
  `targets` (cycle, starting with `local`), `devices[] {name, kind, path}`
  (kind `keyboard|pointer|touchpad`), `links[] {peer, state, scale}` (state
  `connecting|ready|closed`; scale = pointer speed factor).
- `peerinput switch [PEER|local]` — without an argument, the next target in
  the cycle (like the hotkey). Exits when the switch happened (waits for
  the link, up to ~10 s, and for all keys to be released, at most 1 s); prints
  `input goes to X`. Each switch also runs `sshbridge clipboard pull` (machine
  left) and `push` (machine entered) in the background, so copied files follow.
  Switching takes the user's keyboard away from this
  machine: only do it when the user asks.
- `peerinput config [path|check]`, `peerinput restart`,
  `peerinput logs [-n LINES] [-f]`, `peerinput help [COMMAND]`.
- `peerinput daemon` and `peerinput sink` are internal (systemd and the
  sending peer run them); do not invoke them.

## Config

`~/.config/peerinput/config.yml`: `hotkey` (modifiers ctrl/alt/shift/super +
one key, US-layout names), `targets` (peer names; default all sshbridge peers;
`local` is implied and rejected), `devices` (name substrings; default all
keyboards, pointers, touchpads), `scale` (peer name → pointer speed factor
> 0; default peer screen width / local screen width, via `kscreen-doctor`
or DRM modes). Apply with `peerinput restart`.

## Gotchas

- Stop deskflow before using peerinput; both act on the same input.
- The daemon grabs keyboards always (replaying them locally through a uinput
  clone) so the hotkey never reaches applications; pointers and touchpads are
  grabbed only while a peer has the input.
- Touchscreens and tablets (`INPUT_PROP_DIRECT`) are never captured.
- Link drop while a peer has input → input returns locally and
  `notify-send` reports it. Peer releases keys after 3 s without frames.
  Links to all targets stay open and reconnect with backoff (5 s → 60 s).
- Both machines must run the same peerinput version; otherwise the link fails
  with `PEER runs another peerinput version`.
- Hotkey names are physical US-layout keys.

## Errors

`peerinput: <message>` on stderr, exit 1; usage errors exit 2 with the usage
line; unknown commands add `Did you mean '<name>'?`. Daemon down:
`daemon not installed; run: peerinput enable`, `daemon not running (STATE);
run: peerinput restart` plus last log lines, or `daemon not answering`.
`cannot open /dev/uinput (permission denied); run: peerinput enable`.
