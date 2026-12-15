---
name: peers
description: Show the user's paired sshbridge machines, their routes and active jobs.
when_to_use: When the user asks which machines are paired or up, or types /sshbridge:peers.
allowed-tools: Bash(sshbridge status *) Bash(sshbridge jobs *)
---

# sshbridge peers

Peers and daemon state:

!`sshbridge status 2>&1 || true`

Jobs:

!`sshbridge jobs 2>&1 | tail -n 15 || true`

Summarize this for the user in a few lines: which peers are reachable and
over which route (lan, tailnet, offline), version differences, and running or
failed jobs. When the daemon is down, give the command the error names. Do not
run further commands unless the user asks.
