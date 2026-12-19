import { expect, test } from 'claude-code/testing'

import { guard, guardRemote } from '../../shared/guard'

const PEERS = ['mainframe']
const decisions = (lines: readonly string[]) => lines.map(line => `${line} => ${guard(line, PEERS)?.decision ?? 'none'}`)
const all = (lines: readonly string[], decision: string) => lines.map(line => `${line} => ${decision}`)

const DENY = [
  'sshbridge pair mainframe',
  'sshbridge mainframe',
  'sshbridge config edit',
  'sshbridge __share sync a b',
  '/usr/local/bin/sshbridge enable',
  'cd /tmp && sshbridge disable',
  'sudo -n sshbridge enable',
  'FOO=1 sshbridge connect mainframe',
  "bash -c 'sshbridge pair x'",
  'echo "$(sshbridge pair x)"',
  'sshbridge run mainframe sshbridge disable',
  "sshbridge run mainframe 'cd /; sshbridge disable'",
  'sshbridge run -d --label x mainframe sshbridge disable',
  'ssh -T mainframe sshbridge disable',
  "ssh mainframe 'cd /; sshbridge disable'",
  'sshbridge reboot mainframe; sshbridge pair x',
]
const ASK = [
  'sshbridge reboot -n mainframe',
  '/usr/local/bin/sshbridge reboot mainframe',
  'command sshbridge update',
  'timeout 5 sshbridge login mainframe',
  'sshbridge input --json switch local',
  'sshbridge unpair mainframe',
  'sshbridge share remove proj',
  'sshbridge restart --force',
  'sshbridge cp -w --delete a/ mainframe:b',
]
const ALLOW = [
  'sshbridge status --json',
  'sshbridge jobs',
  'sshbridge share --json',
  'sshbridge watch 12',
  'sshbridge logs -n 50',
  'sshbridge pair --help',
  ' sshbridge doctor\n',
]
const NONE = [
  'grep -rn "run: sshbridge enable" README.md',
  "git commit -m 'sshbridge pair: fix it'",
  'ls # sshbridge pair x',
  "cat > notes <<'EOF'\nsshbridge pair x\nEOF",
  'sshbridge status > file',
  'sshbridge status; rm -r x',
  'sshbridge status $(touch x)',
  'sshbridge restart',
  'sshbridge cp --delete -n a/ mainframe:b',
  'sshbridge run mainframe ls --delete',
  'sshbridge run mainframe make pair',
  'ls',
]

test('commands that need a human or are internal are denied', () => {
  expect(decisions(DENY)).toEqual(all(DENY, 'deny'))
})

test('commands with consequences are asked about', () => {
  expect(decisions(ASK)).toEqual(all(ASK, 'ask'))
})

test('a lone read-only command is allowed', () => {
  expect(decisions(ALLOW)).toEqual(all(ALLOW, 'allow'))
})

test('everything else is left to the permission settings', () => {
  expect(decisions(NONE)).toEqual(all(NONE, 'none'))
})

test('a command for a peer is judged, but never allowed', () => {
  expect(guardRemote('sshbridge disable')?.decision).toBe('deny')
  expect(guardRemote('sshbridge status')).toBeUndefined()
})
