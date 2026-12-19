---
name: sshbridge
description: Run commands on, copy files to or from, and check the user's other paired machines through sshbridge. Use when the user names a paired peer (listed at session start), says "the other machine", "my desktop/laptop", "on <host>", "copy/send/get to/from <host>", "share/sync a directory with <host>", or asks whether another machine is up.
allowed-tools: Bash(sshbridge status *) Bash(sshbridge jobs *) Bash(sshbridge share list *) Bash(sshbridge doctor *)
---

# sshbridge

sshbridge pairs the user's own machines (LAN, or Tailscale when apart) and
manages their SSH keys and connections. Peer names are lowercase hostnames.

## Before acting

- Name the peer and the command before running anything that changes or
  deletes data on a peer.
- Always pass PEER (and the share NAME, the PATHs) explicitly. The CLI can
  leave them out, defaulting to the only peer and the current directory, but
  that breaks once another machine is paired.
- Never run `sshbridge pair`, `enable`, `disable`, `connect`, `config edit` or
  bare `sshbridge PEER`: they need a human at the terminal.
- Ask before `sshbridge unpair PEER`, `share remove`, `restart --force`,
  `sshbridge reboot PEER`, `sshbridge login PEER` (restarts PEER's
  display manager) and `sshbridge update` (sudo password dialog; updates
  this machine only).
- Never invoke `sshbridge relay`, `context`, `input-sink`, `__share`,
  `__input`, `__update`, `__install`, `__plugins`, `__wallet` or `__complete`: peers and hooks call them.

## Look

- `sshbridge status --json` — daemon and peers; `.peers[].route` is `lan`,
  `tailnet` or `offline`, `.peers[].error` holds the last connection error.
  Exits 1 with `sshbridge: daemon not ...` and the reason when it is down.
- `sshbridge status --paired --json` — paired peers, works without the daemon.
- `sshbridge clipboard push|pull PEER` — puts the files copied on this
  machine on PEER's clipboard (push) or PEER's on this one (pull); blocks.
- `sshbridge input [--json]` — where keyboard and pointer input goes;
  `sshbridge input switch [PEER|local]` moves it (only when the user asks:
  it takes the keyboard away from this machine).
- `sshbridge doctor` — one `ok`/`warn`/`FAIL` line per check with the fix;
  exit 1 when a check fails. Run it first when something does not connect.

## Run

- With the tools `mcp__sshbridge__run` and `mcp__sshbridge__copy` (Claude Code),
  use them instead of the commands below: `run` takes bash whatever the peer's
  login shell is. Set `background` for long work; you are told when the job
  ends, so do not poll or `watch`.
- `sshbridge run PEER CMD...` — exit status is the remote command's (255 =
  ssh failure). Options after CMD belong to CMD; `--` is optional.
- The remote login shell runs CMD and may be fish with aliased commands
  (`ls` → `eza`). One CMD argument is a shell command line; several arguments
  are quoted, so `sshbridge run PEER bash -c 'a && b'` passes bash syntax
  intact. Prefer `command ls`.
- `sshbridge run -d [--label TEXT] [--json] PEER CMD...` — background job for long commands; it keeps
  running on the peer through connection drops; output in
  `~/.local/state/sshbridge/jobs/N.log` on this machine.

## Dock (user watches)

When the user wants to see the work, or asks for a dock or a terminal they can
watch, use the dock instead of `run`:

- `sshbridge dock PEER [DIR]` — opens a kitty window docked below this
  session's window, logged into PEER (reuses an open one), and changes into
  DIR when given (`~/src/app` means the peer's home).
- `sshbridge dock run PEER CMD...` — types CMD there; prints its output and
  exits with its status. `-T SECONDS` (before PEER) sets the wait, default 60;
  exit 124 means still running: `sshbridge dock read PEER` to look,
  `sshbridge dock interrupt PEER` for Ctrl-C. A busy dock refuses new commands.
- `sshbridge dock close PEER` when the user is done with it.
- Avoid full-screen programs (`vim`, `top`, `less`); pagers are set to `cat`.
- When it fails with "kitty remote control is off", tell the user the two
  kitty.conf lines from the error; do not edit kitty.conf yourself.

## Copy

- `sshbridge cp -w SOURCE... PEER:DIR` and `sshbridge cp -w PEER:PATH... DEST`
  — scp syntax over rsync. `PEER:` alone is the peer's inbox (`~/Downloads`).
  Remote paths are relative to the remote home. Always pass `-w` so the exit
  status reports the result.
  One SOURCE and a DEST without trailing `/` (not an existing directory)
  names the copy: `cp a.txt PEER:b.txt` writes `b.txt`.
- `send`/`get` are the same with `PEER PATH... [-t DIR] [-a] [-w]`. Without
  a terminal they queue the job unless `-w`.
- `.git` and files git ignores on the sending side are skipped; pass `-a`
  to copy them. An identical active job is reused, not duplicated.
- `-n` (dry run) prints what would be copied or deleted, copying nothing.
  `--delete` removes destination files the source lacks (moved to
  `.sshbridge-trash/` there); preview it with `-n` first and ask the user
  before a real `--delete`.

## Share

Shared directories stay in two-way sync with peers; prefer them over repeated
copies when the user wants a directory kept the same on both machines.

- `sshbridge share --json` — array of `name`, `path`, `live`, `peers[]`
  (`peer`, `state` `waiting|syncing|synced|offline|failed`, `synced_at`,
  `error`, `conflicts`).
- `sshbridge share add [-n NAME] [-m] DIR PEER...` — the peer keeps it in
  `~/Shared/NAME`; prints `PEER: PATH` or `PEER: not reached (...)`. `-m`
  syncs only on `share sync`.
- `sshbridge share sync NAME [PEER]` — syncs now; exit 1 when a peer failed.
- `sshbridge share remove NAME [PEER...]` — stops sharing; files stay.
- `.git`, gitignored files and empty directories never sync. When both sides
  changed a file, the older becomes `NAME.conflict-MACHINE-TIME.EXT`; deleted
  files go to `.sshbridge-trash/` in the share.

## Jobs

- `sshbridge jobs --json`, `sshbridge watch N` (exit 0 when done),
  `sshbridge cancel N`. Pass N explicitly: `cancel` without N fails (exit 2)
  when not on a terminal, and `watch` without N may pick another job.
- `--json` on `cp`, `send`, `get` and `run -d` prints
  `{"job":{"id":N,...},"queued":BOOL}`; with `--wait` the finished job.

## Errors

Errors print `sshbridge: <message>` and exit 1; usage errors exit 2 and print
the usage line. A down daemon names its cause and the next command
(`sshbridge restart`, `sshbridge logs -n 50`); report those to the user rather
than running `enable`.

Plain `ssh PEER`, `scp` and `rsync -e ssh` also work for paired peers.
