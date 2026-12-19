import type { On } from 'claude-code'
import { expect, mock, test } from 'claude-code/testing'

const ROSTER = 'sshbridge peers paired with this machine:\n- mainframe: me@10.0.0.2, lan'
const OFFLINE = ROSTER.replace('lan', 'offline (3m ago)')
const LOG = '/state/jobs/7.log'
const JOB = { id: 7, kind: 'run', peer: 'mainframe', state: 'running', label: 'run mainframe: make', log: LOG }
const PEER = { name: 'mainframe', address: '10.0.0.2', route: 'lan' }
const SHARE = {
  name: 'rex',
  path: '/rex',
  live: true,
  peers: [{ peer: 'mainframe', state: 'failed', error: 'not a directory', conflicts: [] }],
}

const TICK_MS = 100
// The kit waits a second at each step while the event stream stays open.
const STREAMING = { timeoutMs: 20_000 }

type Answer = { exitCode?: number; stdout?: string; stderr?: string }

// Stands for the engine, the sshbridge binary and its event stream, which
// sends what `send` is given.
function engine(on: On, answers: Record<string, Answer> = {}) {
  const ran: string[][] = []
  const toasts: string[] = []
  const prompts: { text: string }[] = []
  const tools: string[] = []
  const queue: string[] = []
  const session = { state: 'idle', isNameTaken: false }
  const clock = mock.clock(on)

  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('session.info', () => ({ value: { state: { status: session.state } } as never }))
  on('ui.log', () => ({ value: undefined }))
  on('env.get', () => ({ value: '/home/me' }))
  on('command.register', (_, e) => (session.isNameTaken ? { deny: 'it is taken' } : { value: { command: e.name } }))
  on('tool.register', (_, e) => {
    tools.push(e.name)
    return { value: { tool: `mcp__sshbridge__${e.name}` } }
  })
  on('ui.toast', (_, e) => {
    toasts.push(String(e.text))
    return { value: undefined }
  })
  on('ui.open', () => ({ value: { isPlaced: true } }))
  on('prompt.compose', () => ({ sections: [{ id: 'intro', text: 'core', scope: 'shared' }] }))
  on('prompt.submit', (_, e) => {
    prompts.push({ text: e.text })
    return { text: e.text, context: e.context }
  })
  on('process.run', (_, e) => {
    const argv = [...e.argv]
    ran.push(argv)
    const key = argv[0] === 'sshbridge' ? String(argv[1]) : String(argv[0])
    const { exitCode = 0, stdout = key === 'context' ? ROSTER : '', stderr = '' } = answers[key] ?? {}
    return { value: { exitCode, stdout, stderr, isStdoutTruncated: false, isStderrTruncated: false } }
  })
  on('process.spawn', async function* () {
    for (;;) {
      while (queue.length > 0) yield { stream: 'stdout' as const, text: queue.shift() ?? '' }
      await clock.sleep(TICK_MS)
    }
  })

  return {
    ran,
    toasts,
    prompts,
    tools,
    answers,
    session,
    async until(isDone: () => boolean | Promise<boolean>) {
      for (let i = 0; i < 100; i++) {
        if (await isDone()) return
        await clock.advance(TICK_MS)
      }
      throw new Error('it never happened')
    },
    send(topic: string, data: unknown) {
      queue.push(`${JSON.stringify({ topic, data })}\n`)
    },
  }
}

const START = { cwd: '/repo', surface: 'terminal', isInteractive: true } as const
const COMPOSE = { model: 'm', promptModel: 'm', surfaces: [], tools: [], outputStyle: null, traits: [] } as const

test('the peers join the system prompt and both tools are offered', async ($, on) => {
  const { tools } = engine(on)
  await $.session.start(START)
  expect(tools).toEqual(['run', 'copy'])
  const { sections } = await $.prompt.compose(COMPOSE)
  expect(sections.find(one => one.id === 'sshbridge:peers')?.text).toMatch(
    /mainframe: me@10\.0\.0\.2, lan[\s\S]*mcp__sshbridge__run/,
  )
})

test('a taken /bridge leaves the rest working', async ($, on) => {
  const { tools, session } = engine(on)
  session.isNameTaken = true
  await $.session.start(START)
  expect(tools).toEqual(['run', 'copy'])
})

test('without peers nothing is added', async ($, on) => {
  const { tools } = engine(on, { context: { stdout: '' } })
  await $.session.start(START)
  expect(tools).toEqual([])
  expect((await $.prompt.compose(COMPOSE)).sections.length).toBe(1)
})

test('a changed route reaches Claude once, beside the next prompt, and the person as a toast', STREAMING, async ($, on) => {
  const { send, toasts, answers, until } = engine(on)
  await $.session.start(START)
  send('peers', [PEER])
  answers.context = { stdout: OFFLINE }
  send('peers', [{ ...PEER, route: null }])
  await until(() => toasts.length > 0)
  expect(toasts).toEqual(['mainframe: offline'])

  const contextOf = async () => ((await $.prompt.submit({ text: 'hi', wait: true, origin: { kind: 'composer' } })) as { context?: readonly string[] }).context
  let note: readonly string[] | undefined
  await until(async () => (note = await contextOf()) !== undefined)
  expect(note?.[0]).toMatch(/peers changed[\s\S]*offline/)
  expect(await contextOf()).toBeUndefined()
})

test('run passes the command to bash on the peer and reports its exit status', async ($, on) => {
  const { ran } = engine(on, { run: { exitCode: 2, stdout: 'out\n', stderr: 'bad\n' } })
  await $.session.start(START)
  const done = await $.tool.run({
    tool_use_id: 't', tool: 'mcp__sshbridge__run',
    peer: 'mainframe',
    command: 'make -j8',
    directory: '~/src',
  })
  expect(ran.at(-1)).toEqual([
    'sshbridge', 'run', 'mainframe', 'bash', '-c', 'cd -- "$1" || exit; eval "$2"', 'sshbridge', '~/src', 'make -j8',
  ])
  expect(String(done.result)).toBe('out\n\nstderr:\nbad\n\nExit status 2')
  const unknown = await $.tool.run({ tool_use_id: 't', tool: 'mcp__sshbridge__run', peer: 'nope', command: 'ls' })
  expect(unknown.deny).toMatch(/not a paired peer; paired: mainframe/)
})

test('a background run is labelled with its own command, where sshbridge can', async ($, on) => {
  const { ran, answers } = engine(on, { run: { stdout: '{"job":{"id":7},"queued":true}' } })
  await $.session.start(START)
  const start = () =>
    $.tool.run({
      tool_use_id: 't', tool: 'mcp__sshbridge__run', peer: 'mainframe', command: 'make', directory: '~/src', background: true,
    })
  await start()
  expect(ran.at(-1)?.slice(0, 6)).toEqual(['sshbridge', 'run', '-d', '--json', '--label=cd ~/src && make', 'mainframe'])

  answers.run = { exitCode: 2, stderr: "sshbridge: unknown option '--label=cd ~/src && make'" }
  await start()
  expect(ran.at(-1)?.slice(0, 5)).toEqual(['sshbridge', 'run', '-d', '--json', 'mainframe'])
})

test('copy expands ~ on this side only', async ($, on) => {
  const { ran } = engine(on, { cp: { stdout: 'done  1KB' } })
  await $.session.start(START)
  await $.tool.run({ tool_use_id: 't', tool: 'mcp__sshbridge__copy', sources: ['~/a'], destination: 'mainframe:~/b', all: true })
  expect(ran.at(-1)).toEqual(['sshbridge', 'cp', '--wait', '--all', '--', '/home/me/a', 'mainframe:~/b'])
})

test('a background run wakes Claude once when it ends', STREAMING, async ($, on) => {
  const { send, prompts, until } = engine(on, {
    run: { stdout: '{"job":{"id":7},"queued":true}' },
    tail: { stdout: 'all built\n' },
  })
  await $.session.start(START)
  await $.tool.run({ tool_use_id: 't', tool: 'mcp__sshbridge__run', peer: 'mainframe', command: 'make', background: true })
  send('jobs', [JOB])
  send('jobs', [{ ...JOB, state: 'done', outcome: 'exit 0 in 3m' }])
  await until(() => prompts.length > 0)
  send('jobs', [{ ...JOB, state: 'done', outcome: 'exit 0 in 3m' }])
  expect(prompts.length).toBe(1)
  expect(prompts[0]?.text).toMatch(/job 7 done: run mainframe: make \(exit 0 in 3m\)[\s\S]*all built/)
})

test('a job started in Bash is reported, one Bash watched to its end is not', STREAMING, async ($, on) => {
  const { send, prompts, toasts, session, until } = engine(on)
  session.state = 'busy'
  on('tool.call', { tool: 'Bash' }, (_, e) => {
    const isWatch = String((e as { command?: unknown }).command).includes('watch')
    return { result: { stdout: isWatch ? 'done  exit 0 in 1s' : 'job 7 queued: run mainframe: make' } }
  })
  await $.session.start(START)
  await $.tool.call({ tool: 'Bash', command: 'sshbridge run -d mainframe make' })
  await $.tool.call({ tool: 'Bash', command: 'sshbridge watch 7' })
  send('jobs', [{ ...JOB, state: 'done' }])
  send('shares', [{ ...SHARE, peers: [{ peer: 'mainframe', state: 'synced', conflicts: [] }] }])
  send('shares', [SHARE])
  await until(() => toasts.length > 0)
  expect(prompts).toEqual([])

  await $.tool.call({ tool: 'Bash', command: 'sshbridge run -d mainframe make' })
  await until(() => prompts.length > 0)
  expect(prompts[0]?.text).toMatch(/job 7 done/)
})

test('the guard asks, denies and allows over the engine verdict', async ($, on) => {
  engine(on)
  on('tool.check', () => ({ decision: 'ask' }))
  await $.session.start(START)
  const check = async (tool: string, input: unknown) => (await $.tool.check({ tool, input })).decision
  expect(await check('Bash', { command: 'sshbridge pair x' })).toBe('deny')
  expect(await check('Bash', { command: 'sshbridge status' })).toBe('allow')
  expect(await check('Bash', { command: 'ls' })).toBe('ask')
  expect(await check('mcp__sshbridge__run', { peer: 'mainframe', command: 'sshbridge disable' })).toBe('deny')
  const deleting = await $.tool.check({
    tool: 'mcp__sshbridge__copy',
    input: { sources: ['a'], destination: 'mainframe:', delete: true },
  })
  expect(deleting.reason).toMatch(/deletes destination files/)
})

test("the user's own rule wins over the read-only allowance", async ($, on) => {
  engine(on)
  on('tool.check', () => ({ decision: 'ask', rule: 'Bash(sshbridge:*)' }))
  await $.session.start(START)
  expect((await $.tool.check({ tool: 'Bash', input: { command: 'sshbridge status' } })).decision).toBe('ask')
})

test('/sshbridge:peers answers without a turn', async ($, on) => {
  engine(on, { status: { stdout: 'PEER mainframe\n' }, jobs: { stdout: 'no jobs\n' } })
  await $.session.start(START)
  const run = await $.command.run({
    command: 'sshbridge:peers',
    args: '',
    origin: { kind: 'composer' },
    presentation: { isFullscreen: false, columns: 80 },
  })
  expect(run.text).toBe('PEER mainframe\n\nno jobs')
})

test('footer and pane show peers, input, jobs and failing shares', async ($, on) => {
  const { ran } = engine(on)
  const bridge = { isUp: true, peers: [PEER], jobs: [{ ...JOB, percent: 40 }], shares: [SHARE], input: { active: 'mainframe' } }
  on('state.get', { plugin: 'sshbridge', key: 'bridge' }, () => ({
    value: { value: { shape: 'bridge-1', value: bridge }, version: 1 },
  }))
  on('ui.render', ($, e) => {
    const { Text } = $.ui.resolve(e)
    return <Text>{e.component === 'SessionMode' ? e.props.modes.join('|') : ''}</Text>
  })

  const footer = await $.ui.mount({
    plugin: 'sshbridge',
    surface: 'terminal',
    component: 'SessionMode',
    props: { modes: ['focus'] },
  })
  expect((await footer.find({ type: 'Text' }))?.text).toBe(
    'focus|⇄ mainframe lan · input: mainframe · job 7 40% · share rex failed',
  )
  await footer.unmount()

  for (const surface of ['terminal', 'desktop', 'vscode', 'mobile'] as const) {
    const pane = await $.ui.mount({
      plugin: 'sshbridge',
      surface,
      component: 'Pane',
      requestId: 'sshbridge',
      props: {
        title: 'sshbridge',
        isFocused: false,
        bodyColumns: 60,
        placement: 'dock',
        scroll: { offset: 0, bodyRows: 20 },
        view: {},
      },
    })
    expect(await pane.find({ type: 'Text', text: /rex with mainframe: failed not a directory/ })).toBeDefined()
    await pane.press({ key: 'cancel-7' })
    expect(ran.at(-1)).toEqual(['sshbridge', 'cancel', '7'])
    await pane.unmount()
  }
})
