#!/usr/bin/env bash
# Installs the sshbridge agent plugin for Claude Code, or updates it to the
# newest commit on GitHub when it is already installed.
# Usage: tools/install-plugin.sh
set -euo pipefail

marketplace=sshbridge
plugin=sshbridge@sshbridge
repo=shpeckman/sshbridge

die() { echo "install-plugin: $*" >&2; exit 1; }

case $# in
  0) ;;
  *) echo "usage: tools/install-plugin.sh" >&2; exit 2 ;;
esac

command -v claude >/dev/null 2>&1 || die "claude not found in PATH"

if claude plugin marketplace list --json | grep -q "\"name\": \"$marketplace\""; then
  claude plugin marketplace update "$marketplace"
else
  claude plugin marketplace add "$repo"
fi

if claude plugin list --json | grep -q "\"id\": \"$plugin\""; then
  claude plugin update "$plugin"
else
  claude plugin install "$plugin"
fi

echo "Restart Claude Code sessions to load the plugin."
echo "Kimi Code CLI has no non-interactive installer; run in kimi:"
echo "  /plugins install $(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/agent"
