// The tools Claude calls to work on a peer: `run` and `copy`.

import type { EngineInterface } from 'claude-code'

import { peerNames, sshbridge, track } from './bridge'

export const RUN = 'mcp__sshbridge__run'
export const COPY = 'mcp__sshbridge__copy'

const DEFAULT_TIMEOUT_S = 120
// $.process.run's ceiling.
const MAX_TIMEOUT_S = 600
const OUTPUT_CHARS = 30_000
const SSH_FAILED = 255

export type RunInput = { peer: string; command: string; directory?: string; timeout?: number; background?: boolean }
export type CopyInput = {
  sources: string[]
  destination: string
  all?: boolean
  delete?: boolean
  dry_run?: boolean
  background?: boolean
}

// Runs $2 in directory $1 with bash, whatever the peer's login shell is.
const SCRIPT = 'cd -- "$1" || exit; eval "$2"'

type Answer = { result: string; content: [{ type: 'text'; text: string }] } | { deny: string }

const answer = (text: string): Answer => ({ result: text, content: [{ type: 'text', text }] })

/** Offers Claude both tools. */
export async function registerTools($: EngineInterface) {
  await $.tool.register({
    name: 'run',
    title: 'sshbridge run',
    description:
      "Runs a bash command line on one of the user's paired machines (sshbridge peers) and returns its output and exit status. " +
      "It starts in the peer's home unless directory is given. " +
      `Set background for anything longer than ${MAX_TIMEOUT_S} seconds: it keeps running through connection drops, and you are told when it ends, so do not poll.`,
    inputSchema: {
      type: 'object',
      properties: {
        peer: { type: 'string', description: 'Name of the paired peer' },
        command: { type: 'string', description: 'bash command line to run there' },
        directory: { type: 'string', description: "Directory on the peer; ~/... is the peer's home" },
        timeout: { type: 'number', description: `Seconds to wait, ${DEFAULT_TIMEOUT_S} by default, at most ${MAX_TIMEOUT_S}` },
        background: { type: 'boolean', description: 'Run as a job and return at once' },
      },
      required: ['peer', 'command'],
    },
    isDeferred: false,
    isConcurrencySafe: true,
    runsCode: true,
  })
  await $.tool.register({
    name: 'copy',
    title: 'sshbridge copy',
    description:
      'Copies files or directories between this machine and a paired sshbridge peer, scp style, and waits until done. ' +
      "PEER:PATH marks the remote side, relative to the peer's home; PEER: alone is its inbox. " +
      'One source and a destination without trailing / names the copy; a directory source ending in / copies its contents. ' +
      '.git and files git ignores are skipped unless all is true.',
    inputSchema: {
      type: 'object',
      properties: {
        sources: { type: 'array', items: { type: 'string' }, minItems: 1, description: 'Local paths, or PEER:PATH on one peer' },
        destination: { type: 'string', description: 'PEER:PATH or PEER: when the sources are local, else a local path' },
        all: { type: 'boolean', description: 'Include .git and files git ignores' },
        delete: { type: 'boolean', description: 'Delete destination files the sources lack (kept in .sshbridge-trash/); preview with dry_run first' },
        dry_run: { type: 'boolean', description: 'List what would be copied or deleted; copy nothing' },
        background: { type: 'boolean', description: 'Return at once; you are told when the copy ends' },
      },
      required: ['sources', 'destination'],
    },
    isDeferred: false,
    isConcurrencySafe: true,
  })
}

// The end of *text*, where errors and results stand.
function tail(text: string): string {
  const trimmed = text.trimEnd()
  if (trimmed.length <= OUTPUT_CHARS) return trimmed
  return `[${trimmed.length - OUTPUT_CHARS} earlier characters left out]\n${trimmed.slice(-OUTPUT_CHARS)}`
}

// Drops the control sequences of progress lines.
const plain = (text: string) => text.replace(/\x1b\[[0-9;]*[A-Za-z]/g, '').replace(/\r/g, '\n').replace(/\n{2,}/g, '\n').trim()

async function startJob($: EngineInterface, args: readonly string[], isInteractive: boolean): Promise<Answer> {
  const { exitCode, stdout, stderr } = await sshbridge($, args)
  if (exitCode !== 0) return { deny: plain(stderr) || `sshbridge exited with ${exitCode}` }
  const { job, queued } = JSON.parse(stdout) as { job: { id: number }; queued: boolean }
  const started = queued ? `Job ${job.id} started.` : `Job ${job.id} already does this.`
  if (!isInteractive) return answer(`${started} Follow it with: sshbridge watch ${job.id}`)
  await track($, job.id)
  return answer(`${started} You will be told when it ends; do not poll.`)
}

// Starts a background run listed by its own command rather than the wrapper's.
async function startRun($: EngineInterface, input: RunInput, remote: readonly string[], isInteractive: boolean): Promise<Answer> {
  const label = input.directory ? `cd ${input.directory} && ${input.command}` : input.command
  const started = await startJob($, ['run', '-d', '--json', `--label=${label}`, ...remote], isInteractive)
  // sshbridge before 0.9 knows no --label and started nothing.
  return 'deny' in started && started.deny.includes("unknown option '--label")
    ? startJob($, ['run', '-d', '--json', ...remote], isInteractive)
    : started
}

function isTimeout(error: unknown): boolean {
  return /time(d)? ?out|still running/i.test(String(error))
}

/** Serves a call of the `run` tool. */
export async function run($: EngineInterface, input: RunInput, isInteractive: boolean): Promise<Answer> {
  const peers = peerNames()
  if (!peers.includes(input.peer)) return { deny: `'${input.peer}' is not a paired peer; paired: ${peers.join(', ') || 'none'}` }
  const remote = [input.peer, 'bash', '-c', SCRIPT, 'sshbridge', input.directory ?? '~', input.command]
  if (input.background) return startRun($, input, remote, isInteractive)

  const seconds = Math.min(Math.max(input.timeout ?? DEFAULT_TIMEOUT_S, 1), MAX_TIMEOUT_S)
  try {
    const { exitCode, stdout, stderr } = await sshbridge($, ['run', ...remote], seconds * 1000)
    if (exitCode === SSH_FAILED) return { deny: `cannot reach ${input.peer}, or the command exited with 255: ${tail(stderr)}` }
    const parts = [tail(stdout), stderr.trim() && `stderr:\n${tail(stderr)}`, exitCode !== 0 && `Exit status ${exitCode}`]
    return answer(parts.filter(Boolean).join('\n\n') || '(no output)')
  } catch (error) {
    if (!isTimeout(error)) throw error
    return { deny: `Stopped waiting after ${seconds} seconds; the command may still run on ${input.peer}. Use background for long commands.` }
  }
}

/** Serves a call of the `copy` tool. */
export async function copy($: EngineInterface, input: CopyInput, isInteractive: boolean): Promise<Answer> {
  const home = await $.env.get('HOME')
  // No shell expands ~ here; on the remote side sshbridge does.
  const path = (text: string) => (home && text.startsWith('~/') ? home + text.slice(1) : text)
  const flags = [input.all && '--all', input.delete && '--delete', input.dry_run && '--dry-run'].filter(flag => typeof flag === 'string')
  const paths = ['--', ...input.sources.map(path), path(input.destination)]
  if (input.background && !input.dry_run) return startJob($, ['cp', '-d', '--json', ...flags, ...paths], isInteractive)

  try {
    const { exitCode, stdout, stderr } = await sshbridge($, ['cp', '--wait', ...flags, ...paths], MAX_TIMEOUT_S * 1000)
    const text = tail(plain(`${stdout}\n${stderr}`))
    return exitCode === 0 ? answer(text || 'Nothing to copy.') : { deny: text || `sshbridge cp exited with ${exitCode}` }
  } catch (error) {
    if (!isTimeout(error)) throw error
    return { deny: `The copy still runs after ${MAX_TIMEOUT_S} seconds; see: sshbridge jobs` }
  }
}
