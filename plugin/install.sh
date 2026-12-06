#!/usr/bin/env bash
# Installs the sshbridge agent plugin for Claude Code and Kimi Code CLI, or
# updates it where it is already installed.
#
# Claude Code: installs from GitHub's newest commit and turns on auto-update
# for the sshbridge marketplace in ~/.claude/settings.json.
# Kimi Code: copies this directory to $KIMI_CODE_HOME/plugins/managed/sshbridge
# (KIMI_CODE_HOME, as in kimi, defaults to ~/.kimi-code) and registers it in installed.json.
#
# Each agent is skipped when it is not installed; exit 3 when neither is.
# Usage: plugin/install.sh
set -euo pipefail

marketplace=sshbridge
plugin=sshbridge@sshbridge
repo=shpeckman/sshbridge
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
kimi_home=${KIMI_CODE_HOME:-$HOME/.kimi-code}

die() { echo "install.sh: $*" >&2; exit 1; }

case $# in
  0) ;;
  *) echo "usage: plugin/install.sh" >&2; exit 2 ;;
esac

command -v python3 >/dev/null 2>&1 || die "python3 not found in PATH"

claude=false kimi=false
command -v claude >/dev/null 2>&1 && claude=true
{ command -v kimi >/dev/null 2>&1 || [ -d "$kimi_home" ]; } && kimi=true
$claude || $kimi || { echo "install.sh: neither claude nor kimi found" >&2; exit 3; }

install_claude() {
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

install_kimi() {
  python3 - "$here" "$kimi_home" <<'PY'
import json, os, shutil, sys
from datetime import datetime, timezone
source, home = sys.argv[1], sys.argv[2]
plugins = os.path.join(home, "plugins")
root = os.path.join(plugins, "managed", "sshbridge")
index = os.path.join(plugins, "installed.json")

staging = root + ".new"
shutil.rmtree(staging, ignore_errors=True)
shutil.copytree(source, staging, ignore=shutil.ignore_patterns("install.sh"))
shutil.rmtree(root, ignore_errors=True)
os.replace(staging, root)

data = {"version": 1, "plugins": []}
if os.path.exists(index):
    with open(index) as f:
        data = json.load(f)
now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
old = next((p for p in data["plugins"] if p.get("id") == "sshbridge"), {})
data["plugins"] = [p for p in data["plugins"] if p.get("id") != "sshbridge"] + [{
    "id": "sshbridge",
    "root": root,
    "source": "local-path",
    "enabled": old.get("enabled", True),
    "installedAt": old.get("installedAt", now),
    "updatedAt": now,
    "originalSource": source,
}]
tmp = index + ".tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(tmp, index)
print("Kimi Code: " + ("updated" if old else "installed") + " " + root)
PY

  echo "Kimi Code: run /plugins reload in open sessions, or start a new one."
}

if $claude; then install_claude; fi
if $kimi; then install_kimi; fi
