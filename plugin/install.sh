#!/usr/bin/env bash
# Installs the sshbridge agent plugin for Claude Code and the sshbridge
# extension for pi, or updates them where they are already installed.
#
# Claude Code: installs from GitHub's newest commit and turns on auto-update
# for the sshbridge marketplace in ~/.claude/settings.json.
# pi: installs this directory as a pi package (package.json), loaded in place.
#
# Each agent is skipped when it is not installed; exit 3 when neither is.
# Usage: plugin/install.sh
set -euo pipefail

marketplace=sshbridge
plugin=sshbridge@sshbridge
repo=shpeckman/sshbridge
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

die() { echo "install.sh: $*" >&2; exit 1; }

case $# in
  0) ;;
  *) echo "usage: plugin/install.sh" >&2; exit 2 ;;
esac


claude=false pi=false
command -v claude >/dev/null 2>&1 && claude=true
command -v pi >/dev/null 2>&1 && pi=true
$claude || $pi || { echo "install.sh: neither claude nor pi found" >&2; exit 3; }

install_claude() {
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

  # Other installed plugins from this marketplace (peerbox).
  claude plugin list --json | python3 -c '
import json, sys
for entry in json.load(sys.stdin):
    if entry.get("id", "").endswith("@" + sys.argv[1]) and entry["id"] != sys.argv[2]:
        print(entry["id"])
' "$marketplace" "$plugin" | while read -r other; do claude plugin update "$other"; done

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

  echo "Claude Code: restart sessions to load the plugin."
}

install_pi() {
  # A local path loads in place, so each sshbridge release updates it.
  if pi list 2>/dev/null | grep -qxF "    $here"; then
    echo "pi: already installed from $here"
  else
    pi install "$here"
    echo "pi: installed from $here"
  fi
  echo "pi: run /reload in open sessions, or start a new one."
}

if $claude; then install_claude; fi
if $pi; then install_pi; fi
