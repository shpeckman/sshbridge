#!/usr/bin/env bash
# Installs the sshbridge agent plugin for Claude Code, or updates it to the
# newest commit on GitHub when it is already installed, and turns on
# auto-update for the sshbridge marketplace in ~/.claude/settings.json.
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
command -v python3 >/dev/null 2>&1 || die "python3 not found in PATH"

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

# Third-party marketplaces do not auto-update unless their settings entry says so.
python3 - "$marketplace" "$repo" <<'PY'
import json, os, sys
name, repo = sys.argv[1], sys.argv[2]
path = os.path.expanduser("~/.claude/settings.json")
settings = {}
if os.path.exists(path):
    with open(path) as f:
        settings = json.load(f)
entry = settings.setdefault("extraKnownMarketplaces", {}).setdefault(
    name, {"source": {"source": "github", "repo": repo}})
if entry.get("autoUpdate") is not True:
    entry["autoUpdate"] = True
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(settings, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)
    print(f"Turned on auto-update for marketplace {name}.")
PY

echo "Restart Claude Code sessions to load the plugin."
echo "Kimi Code CLI has no non-interactive installer; run in kimi:"
echo "  /plugins install $(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/agent"
