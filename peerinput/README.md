# peerinput

Share this machine's keyboard, touchpad and mouse with your other machines,
like deskflow, over [sshbridge](https://github.com/shpeckman/sshbridge).
Press a hotkey and the input goes to the next paired peer; press it again to
come back.

Input travels as raw evdev events over an ssh connection to the peer, where
`peerinput sink` replays them through uinput devices that copy the originals
(touchpads included, so the peer's libinput does gestures, tapping and
scrolling with its own settings). Clipboard sharing is sshbridge's
(`clipboard:` in its config). On every switch peerinput runs
`sshbridge clipboard pull` for the machine input leaves and
`sshbridge clipboard push` for the one it goes to, so files copied on one
machine can be pasted on the other (needs `wl-clipboard` on both).

## Requirements

- Linux on both machines, paired with sshbridge (`sshbridge pair`).
- [Crystal](https://crystal-lang.org) ≥ 1.21 to build.
- Read access to `/dev/input/event*` on the machine that shares its input and
  write access to `/dev/uinput` on both; `peerinput enable` sets this up.

## Install

On every machine that sends or receives input:

```sh
make install          # builds and installs /usr/local/bin/peerinput (sudo)
peerinput enable      # udev rule + input group (asks before sudo), user service
```

After `enable` added you to the `input` group, log out and back in, then
`peerinput restart`. Stop deskflow (or any other input sharing) first: both
would act on the same keys.

Undo with `peerinput disable` (and `make uninstall`).

## Use

Press **ctrl+alt+space** to cycle: this machine → each peer → this machine.
The switch happens once every key is released (at most one second later;
keys still down are then released on the side losing the input), so the
hotkey's modifiers never get stuck on either side. While a peer has the input, this machine sees
none of it.

| Command | Does |
| --- | --- |
| `peerinput switch [PEER\|local]` | Send input to PEER or back here; without an argument, to the next in the cycle |
| `peerinput status [--json]` | Where input goes, captured devices, connections |
| `peerinput config [path\|check]` | Effective config, its file, validation |
| `peerinput restart` | Restart the daemon (after config changes) |
| `peerinput logs [-n LINES] [-f]` | The daemon's log |
| `peerinput enable` / `disable` | Set up / remove device access and the service |
| `peerinput help [COMMAND]` | Help |

The daemon keeps a connection open to every target, so switching is
instant, and reconnects in the background (after 5 s, doubling up to a
minute) when one drops. If it drops while the peer has the input, the input
comes back here and a desktop notification says why. On
the peer, keys and touches are released when the stream stalls for 3 seconds,
and its virtual devices disappear with the connection.

## Configuration

`~/.config/peerinput/config.yml`; every key is optional:

```yaml
hotkey: ctrl+alt+space   # modifiers (ctrl, alt, shift, super) + one key
targets: [mainframe]     # peers the hotkey cycles through; default: all sshbridge peers
devices: [Touchpad, AT Translated]   # name substrings to capture; default: every keyboard, mouse, touchpad
scale: {mainframe: 1.5}  # pointer speed factor per peer; default: peer screen width / this screen width
```

Pointer motion on a peer is scaled by its screen width over this machine's
(logical pixels, all monitors side by side), so crossing the screen takes
the same hand movement on both. Touchpads keep gestures and taps intact.
`peerinput status` shows the factor in use; `scale` overrides it.

Keys: `a`–`z`, `0`–`9`, `f1`–`f12`, `space`, `tab`, `enter`, `esc`,
`backspace`, `grave`, `minus`, `equal`, `leftbrace`, `rightbrace`,
`semicolon`, `apostrophe`, `backslash`, `comma`, `dot`, `slash`, `capslock`,
`scrolllock`, `pause`, `insert`, `delete`, `home`, `end`, `pageup`,
`pagedown`, `up`, `down`, `left`, `right`. Key names follow the US layout's
physical positions.

Apply changes with `peerinput restart`. Device hotplug is picked up within 2
seconds.

## Errors

Errors print `peerinput: <message>` to stderr and exit 1; usage errors exit 2
with the command's usage line.

## License

MIT
