// Claude Code mod for sshbridge: the paired peers in the system prompt, the
// `run` and `copy` tools, live state in the footer and a pane, reports of jobs
// that end, and the guard on sshbridge commands.
//
// Everything goes through the `sshbridge` binary; without it the mod does
// nothing but guard.

import type { EngineInterface, Register } from 'claude-code'

import { guard, guardRemote } from '../../shared/guard'
import type { Verdict } from '../../shared/guard'
import type { Bridge } from '../types'
import {
  afterShell, beforeShell, bridgeOf, follow, isActive, isFailing, loadRoster, peerNames, rosterNews, rosterText, sshbridge,
} from './bridge'
import { COPY, RUN, copy, registerTools, run } from './tools'
import type { CopyInput, RunInput } from './tools'

const PANE = 'sshbridge'
const PANE_COMMAND = 'bridge'
const SECTION_ID = 'sshbridge:peers'
const JOB_ROWS = 15
const TOOL_HINT =
  `Use ${RUN} and ${COPY} for commands and files on a peer. ` +
  'You are told when a background job you started ends, and when the peers change.'

let hasTools = false
let isInteractive = false

async function offerTools($: EngineInterface) {
  if (hasTools || peerNames().length === 0) return
  hasTools = true
  await registerTools($)
}

// The guard's verdict on a tool's input, whichever of the guarded tools it is for.
function verdictOn(tool: string, input: unknown): Verdict | undefined {
  if (tool === COPY) {
    const { delete: isDeleting, dry_run: isDryRun } = input as CopyInput
    return isDeleting && !isDryRun ? { decision: 'ask', reason: 'This copy deletes destination files the sources lack.' } : undefined
  }
  const command = String((input as { command?: unknown }).command ?? '')
  return tool === RUN ? guardRemote(command, peerNames()) : guard(command, peerNames())
}

/** Returns the footer label, or undefined when there is nothing to show. */
function label({ isUp, peers, jobs, shares, input }: Bridge): string | undefined {
  if (!isUp || peers.length === 0) return undefined
  const active = jobs.filter(isActive)
  const first = active[0]
  const failing = shares.filter(share => share.peers.some(isFailing)).map(share => share.name)
  const parts = [
    ...peers.map(peer => `${peer.name} ${peer.route ?? 'offline'}`),
    input?.active !== undefined && input.active !== 'local' && `input: ${input.active}`,
    first !== undefined && `job ${first.id} ${first.percent != null ? `${first.percent}%` : first.state}`,
    active.length > 1 && `+${active.length - 1} jobs`,
    failing.length > 0 && `share ${failing.join(', ')} failed`,
  ]
  return `⇄ ${parts.filter(Boolean).join(' · ')}`
}

async function peersReport($: EngineInterface) {
  const [status, jobs] = await Promise.all([sshbridge($, ['status']), sshbridge($, ['jobs'])])
  const recent = jobs.stdout.trimEnd().split('\n')
  const rows = recent.length > JOB_ROWS + 1 ? [recent[0], ...recent.slice(-JOB_ROWS)] : recent
  const text = [status.stdout.trimEnd() || status.stderr.trimEnd(), jobs.exitCode === 0 ? rows.join('\n') : '']
  return { text: text.filter(part => part !== '').join('\n\n') }
}

// Runs a pane button's command and shows what failed.
async function act($: EngineInterface, args: readonly string[]) {
  const { exitCode, stdout, stderr } = await sshbridge($, args)
  $.ui.toast((exitCode === 0 ? stdout : stderr || stdout).trim())
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    isInteractive = e.isInteractive
    if (await loadRoster($)) {
      await offerTools($)
      if (isInteractive) {
        follow($, () => offerTools($))
        // Refused when a command of that name exists; the rest works without it.
        await $.command
          .register({ name: PANE_COMMAND, description: 'Show sshbridge peers, jobs and shares in a pane' })
          .catch(error => $.ui.log(`/${PANE_COMMAND}: ${String(error)}`, { to: 'debug' }))
      }
    }
    return next(e)
  })

  on('prompt.compose', async ($, e, next) => {
    const composed = await next(e)
    if (e.traits.includes('bare') || rosterText() === '') return composed
    const text = hasTools ? `${rosterText()}\n\n${TOOL_HINT}` : rosterText()
    return { sections: [...composed.sections, { id: SECTION_ID, text, scope: 'session' }] }
  })

  // The system prompt stays as sent, so a change reaches Claude beside the next prompt.
  on('prompt.submit', ($, e, next) => {
    const news = rosterNews()
    return next(news === undefined ? e : { ...e, context: [...(e.context ?? []), news] })
  })

  on('tool.check', { tool: ['Bash', 'Monitor', RUN, COPY] }, async ($, e, next) => {
    const ours = verdictOn(e.tool, e.input)
    if (ours?.decision === 'deny') return ours
    const theirs = await next(e)
    if (ours === undefined || theirs.decision === 'deny') return theirs
    // A read-only command skips the prompt, unless one of the user's rules asks for it.
    if (ours.decision === 'allow') return theirs.decision === 'ask' && theirs.rule !== undefined ? theirs : ours
    return ours
  }).catch(($, e, next) =>
    JSON.stringify(e.input ?? '').includes('sshbridge')
      ? { decision: 'ask', reason: 'The sshbridge guard failed, so this needs your approval.' }
      : next(e),
  )

  on('tool.call', { tool: 'Bash' }, async ($, e, next) => {
    const command = String((e as { command?: unknown }).command ?? '')
    if (!isInteractive || !command.includes('sshbridge')) return next(e)
    await beforeShell($, command)
    const ran = await next(e)
    if (ran.deny === undefined) {
      // Only the engine's own answer has a text; another mod's has the record alone.
      const { stdout } = (ran.result ?? {}) as { stdout?: unknown }
      await afterShell($, command, ran.text ?? String(stdout ?? ''))
    }
    return ran
  }).catch(($, e, next) => next(e))

  on('tool.run', { tool: RUN }, ($, e) => run($, e as unknown as RunInput, isInteractive))
  on('tool.run', { tool: COPY }, ($, e) => copy($, e as unknown as CopyInput, isInteractive))

  // The skill of that name answers when it has arguments or the binary is missing.
  on('command.run', { command: 'sshbridge:peers' }, ($, e, next) =>
    e.args.trim() === '' ? peersReport($) : next(e),
  ).catch(($, e, next) => next(e))

  on('command.run', { command: PANE_COMMAND }, async $ => {
    await $.ui.open({ id: PANE, title: 'sshbridge' })
    return {}
  })

  on('ui.render', { component: 'SessionMode' }, async ($, e, next) => {
    const text = label(await bridgeOf($))
    return next(text === undefined ? e : { ...e, props: { ...e.props, modes: [...e.props.modes, text] } })
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, async ($, e) => {
    const { Box, Text, Button } = $.ui.resolve(e)
    const { isUp, peers, jobs, shares, input } = await bridgeOf($)
    if (!isUp) return <Text dimColor>The sshbridge daemon does not answer. Try: sshbridge doctor</Text>

    return (
      <Box flexDirection="column" gap={1}>
        <Box flexDirection="column">
          <Text bold>Peers</Text>
          {peers.length === 0 && <Text dimColor>None paired.</Text>}
          {peers.map(peer => (
            <Text dimColor={!peer.route}>
              {peer.name} {peer.route ?? 'offline'} {peer.address ?? ''} {peer.error ?? ''}
            </Text>
          ))}
          {input?.active !== undefined && <Text>Input goes to {input.active}</Text>}
        </Box>
        <Box flexDirection="column">
          <Text bold>Jobs</Text>
          {jobs.length === 0 && <Text dimColor>None active or just ended.</Text>}
          {jobs.slice(-JOB_ROWS).map(job => (
            <Box gap={1}>
              <Text dimColor={!isActive(job)}>
                {job.id} {job.state} {job.label} {job.outcome ?? (job.percent != null ? `${job.percent}%` : '')}
              </Text>
              {isActive(job) && (
                <Button key={`cancel-${job.id}`} label="Cancel" onPress={() => void act($, ['cancel', String(job.id)])} />
              )}
            </Box>
          ))}
        </Box>
        <Box flexDirection="column">
          <Text bold>Shares</Text>
          {shares.length === 0 && <Text dimColor>None.</Text>}
          {shares.flatMap(share =>
            share.peers.map(link => (
              <Box gap={1}>
                <Text color={isFailing(link) ? 'error' : undefined}>
                  {share.name} with {link.peer}: {link.state} {link.error ?? ''}
                  {link.conflicts.length > 0 ? ` ${link.conflicts.length} conflict(s)` : ''}
                </Text>
                <Button
                  key={`sync-${share.name}-${link.peer}`}
                  label="Sync"
                  onPress={() => void act($, ['share', 'sync', share.name, link.peer])}
                />
              </Box>
            )),
          )}
        </Box>
      </Box>
    )
  })
}
