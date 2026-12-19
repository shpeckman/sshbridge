/** A paired peer, as `sshbridge events --json` reports it; *route* is absent while it is offline. */
export type Peer = {
  name: string
  address?: string | null
  route?: 'lan' | 'tailnet' | null
  error?: string | null
  version?: string | null
}

/** A job that is active or ended in the last minutes. */
export type Job = {
  id: number
  kind: 'send' | 'get' | 'run'
  peer: string
  state: 'queued' | 'running' | 'done' | 'failed' | 'cancelled' | 'interrupted'
  label: string
  percent?: number | null
  exit_code?: number | null
  outcome?: string | null
  log: string
}

export type Share = {
  name: string
  path: string
  live: boolean
  peers: {
    peer: string
    state: 'waiting' | 'syncing' | 'synced' | 'offline' | 'failed'
    error?: string | null
    conflicts: string[]
  }[]
}

export type Input = { active?: string; pending?: string | null; error?: string } | null

/** The newest data of each topic; *isUp* tells whether the daemon's stream is open. */
export type Bridge = {
  isUp: boolean
  peers: Peer[]
  jobs: Job[]
  shares: Share[]
  input: Input
}

declare module 'claude-code' {
  interface PluginState {
    sshbridge: {
      bridge: Shaped<Bridge>
      /** Ids of the jobs this session started and has not been told the end of. */
      jobs: Shaped<number[]>
    }
  }
}
