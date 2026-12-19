// Decides on sshbridge commands in shell command lines, for the Claude Code mod
// and the pi extension alike. Only commands a shell would run count: text in
// quotes, comments and heredocs does not. A new rule is one entry in RULES.

export type Verdict = { decision: 'allow' | 'ask' | 'deny'; reason: string }

type Rule = {
  decision: 'ask' | 'deny'
  // The words after `sshbridge`, flags left out, that the rule starts with.
  words: readonly (string | RegExp)[]
  // Applies only with one of these flags.
  flags?: readonly string[]
  // Does not apply with one of these flags.
  unless?: readonly string[]
  reason: string
}

const HUMAN = 'needs the user at the terminal; ask them to run it'
const INTERNAL = 'is internal to sshbridge'
const DRY_RUN = ['-n', '--dry-run']

const RULES: readonly Rule[] = [
  { decision: 'deny', words: [/^(pair|enable|disable|connect)$/], reason: HUMAN },
  { decision: 'deny', words: ['config', 'edit'], reason: 'opens an editor; ask the user to run it' },
  { decision: 'deny', words: [/^(relay|context|input-sink|daemon|__\w+)$/], reason: INTERNAL },
  { decision: 'ask', words: ['reboot'], reason: 'reboots the peer' },
  { decision: 'ask', words: ['login'], reason: "restarts the peer's display manager" },
  { decision: 'ask', words: ['update'], reason: 'installs a new sshbridge with sudo' },
  { decision: 'ask', words: ['unpair'], reason: "revokes the peer's access to this machine" },
  { decision: 'ask', words: ['restart'], flags: ['-f', '--force'], reason: 'interrupts running jobs' },
  { decision: 'ask', words: ['input', 'switch'], reason: 'moves the keyboard and mouse to another machine' },
  { decision: 'ask', words: ['share', 'remove'], reason: 'stops syncing a shared directory' },
  {
    decision: 'ask',
    words: [/^(send|get|cp)$/],
    flags: ['--delete'],
    unless: DRY_RUN,
    reason: 'deletes destination files the source lacks',
  },
]

// Allowed without a prompt, when the command line is this one command only.
const READ_ONLY =
  /^(status|jobs|doctor|share( list)?|input( status)?|config( (show|check|path))?|logs( -n ?\d+)?|watch( \d+)?|help( [\w-]+)?|[\w-]+ (--help|-h)|--version|version)( --json| -p| --paired)*$/

// Words that run the command after them.
const WRAPPERS = new Set([
  'command', 'exec', 'env', 'sudo', 'time', 'nohup', 'timeout', 'nice', 'setsid', 'xargs', 'builtin',
  'if', 'then', 'else', 'elif', 'while', 'until', 'do', '!', '{',
])
// Flags of `run` and `dock run` whose value is a word of its own.
const VALUE_FLAGS = new Set(['-T', '--timeout', '--label'])
const SHELLS = new Set(['sh', 'bash', 'zsh', 'fish', 'dash'])
const ASSIGNMENT = /^\w+=/
const HEREDOC = /<<-?\s*(['"]?)(\w+)\1([^\n]*)\n(?:[\s\S]*?\n)??[ \t]*\2(?=\n|$)/g

type Parsed = { commands: string[][]; isSimple: boolean }

// Splits a command line into the commands a shell would run, as words without
// their quotes. Substitutions count as commands of their own. `isSimple` is
// false with any operator, redirection or expansion.
function parse(line: string): Parsed {
  const text = line.replace(HEREDOC, '$3')
  const commands: string[][] = []
  let isSimple = text === line

  // Reads commands from *start* until *end* closes them; returns where it stopped.
  function read(start: number, end: string): number {
    let words: string[] = []
    let word: string | undefined
    let i = start
    const endWord = () => {
      if (word !== undefined) words.push(word)
      word = undefined
    }
    const endCommand = () => {
      endWord()
      if (words.length > 0) commands.push(words)
      words = []
    }
    // Reads `$(...)` or a backtick substitution at i, if there is one.
    const substitution = (): boolean => {
      const open = text.startsWith('$(', i) ? 2 : text[i] === '`' && end !== '`' ? 1 : 0
      if (open === 0) return false
      isSimple = false
      i = read(i + open, open === 2 ? ')' : '`')
      word = (word ?? '') + '$'
      return true
    }

    while (i < text.length) {
      const c = text.charAt(i)
      if (c === end) {
        endCommand()
        return i + 1
      }
      if (c === '\\') {
        if (text[i + 1] !== '\n') word = (word ?? '') + (text[i + 1] ?? '')
        i += 2
      } else if (c === "'") {
        const close = text.indexOf("'", i + 1)
        const stop = close < 0 ? text.length : close
        word = (word ?? '') + text.slice(i + 1, stop)
        i = stop + 1
      } else if (c === '"') {
        word ??= ''
        i++
        while (i < text.length && text[i] !== '"') {
          if (text[i] === '\\') {
            word += text[i + 1] ?? ''
            i += 2
          } else if (!substitution()) {
            if (text[i] === '$') isSimple = false
            word += text.charAt(i)
            i++
          }
        }
        i++
      } else if (substitution()) {
        // read already moved i
      } else if (c === '#' && word === undefined) {
        isSimple = false
        while (i < text.length && text[i] !== '\n') i++
      } else if (c === ' ' || c === '\t') {
        endWord()
        i++
      } else if (c === '<' || c === '>') {
        isSimple = false
        endWord()
        i++
        if (text[i] === '&') i++
      } else if (';&|()\n'.includes(c)) {
        if (text.slice(i).trim() !== '') isSimple = false
        endCommand()
        i++
      } else {
        if ('$*?{'.includes(c)) isSimple = false
        word = (word ?? '') + c
        i++
      }
    }
    endCommand()
    return i
  }

  let at = 0
  while (at < text.length) at = read(at, '')
  return { commands, isSimple: isSimple && commands.length === 1 }
}

const basename = (word: string) => word.slice(word.lastIndexOf('/') + 1)

// The command without assignments and the words that only wrap it.
function unwrap(words: readonly string[]): readonly string[] {
  let i = 0
  let isWrapped = false
  while (i < words.length) {
    const word = words[i] ?? ''
    if (WRAPPERS.has(basename(word))) isWrapped = true
    else if (!ASSIGNMENT.test(word) && !(isWrapped && /^(-|\d+[smhd]?$)/.test(word))) break
    i++
  }
  return words.slice(i)
}

function matches(rule: Rule, plain: readonly string[], flags: ReadonlySet<string>): boolean {
  return (
    rule.words.every((want, i) => {
      const word = plain[i]
      return word !== undefined && (typeof want === 'string' ? want === word : want.test(word))
    }) &&
    (rule.flags === undefined || rule.flags.some(flag => flags.has(flag))) &&
    !rule.unless?.some(flag => flags.has(flag))
  )
}

// The command `sshbridge run` or `dock run` starts on the peer, else undefined.
function remoteCommand(args: readonly string[]): readonly string[] | undefined {
  const skip = args[0] === 'run' ? 1 : args[0] === 'dock' && args.includes('run') ? args.indexOf('run') + 1 : 0
  if (skip === 0) return undefined
  const rest = args.slice(skip)
  while (rest[0]?.startsWith('-')) rest.splice(0, VALUE_FLAGS.has(rest[0]) ? 2 : 1)
  return rest
}

function stricter(a: Verdict | undefined, b: Verdict | undefined): Verdict | undefined {
  return a?.decision === 'deny' || b === undefined ? a : b.decision === 'deny' || a === undefined ? b : a
}

function judgeRemote(words: readonly string[], peers: readonly string[]): Verdict | undefined {
  // One word is a command line for the peer's shell, several are its words.
  return words.length === 1 ? judgeLine(words[0] ?? '', peers) : judge(words, peers)
}

function judge(command: readonly string[], peers: readonly string[]): Verdict | undefined {
  const words = unwrap(command)
  const name = basename(words[0] ?? '')
  if (SHELLS.has(name)) {
    const flag = words.findIndex(word => /^-\w*c$/.test(word))
    return flag > 0 ? judgeLine(words[flag + 1] ?? '', peers) : undefined
  }
  if (name === 'ssh') {
    const start = words.findIndex((word, i) => i > 1 && /(^|[\s/])sshbridge(\s|$)/.test(word))
    return start < 0 ? undefined : judgeRemote(words.slice(start), peers)
  }
  if (name === 'eval') return judgeLine(words.slice(1).join(' '), peers)
  if (name !== 'sshbridge') return undefined

  const args = words.slice(1)
  if (args.length === 2 && (args[1] === '--help' || args[1] === '-h')) return undefined
  const remote = remoteCommand(args)
  if (remote !== undefined) {
    // PEER may be left out, so the command starts at the first or second word.
    const isNamed = peers.length === 0 || peers.includes(remote[0] ?? '')
    return judgeRemote(isNamed ? remote.slice(1) : remote, peers)
  }
  if (args.length === 1 && peers.includes(args[0] ?? '')) {
    return { decision: 'deny', reason: `This sshbridge command opens a shell and ${HUMAN}.` }
  }
  const flags = new Set(args.filter(arg => arg.startsWith('-')))
  const plain = args.filter(arg => !arg.startsWith('-'))
  const rule = RULES.find(one => matches(one, plain, flags))
  return rule && { decision: rule.decision, reason: `This sshbridge command ${rule.reason}.` }
}

function judgeLine(line: string, peers: readonly string[]): Verdict | undefined {
  return parse(line).commands.reduce<Verdict | undefined>((worst, words) => stricter(worst, judge(words, peers)), undefined)
}

/**
 * Returns the verdict on a shell command line, or undefined when it holds
 * nothing the guard knows about, which leaves the decision to the agent's own
 * permissions. *peers* names the paired peers.
 */
export function guard(line: string, peers: readonly string[] = []): Verdict | undefined {
  if (!line.includes('sshbridge')) return undefined
  const verdict = judgeLine(line, peers)
  if (verdict !== undefined) return verdict
  const { commands, isSimple } = parse(line)
  const words = commands[0]
  return isSimple && words?.[0] === 'sshbridge' && READ_ONLY.test(words.slice(1).join(' '))
    ? { decision: 'allow', reason: 'Read-only sshbridge command.' }
    : undefined
}

/** Returns the verdict on running *command* on *peer* through `sshbridge run`. */
export function guardRemote(command: string, peers: readonly string[] = []): Verdict | undefined {
  return command.includes('sshbridge') ? judgeLine(command, peers) : undefined
}
