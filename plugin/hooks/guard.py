"""PreToolUse hook for Claude Code: decides on sshbridge commands in Bash calls.

Read-only commands run without a permission prompt; commands that need a human
at the terminal or are internal are denied; commands that reboot, log in,
update, move the keyboard or delete files ask the user. Everything else gets no
decision, so the user's permission settings apply.
"""

import json
import re
import sys

WORD = r"(?:^|[\s;&|(`])sshbridge\s+"

DENY = [
    (r"(pair|enable|disable|connect)\b", "needs the user at the terminal; ask them to run it"),
    (r"config\s+edit\b", "opens an editor; ask the user to run it"),
    (r"(relay|context|input-sink|__\w+)\b", "is internal to sshbridge"),
]
ASK = [
    (r"reboot\b", "reboots the peer"),
    (r"login\b", "restarts the peer's display manager"),
    (r"update\b", "installs a new sshbridge with sudo"),
    (r"input\s+switch\b", "moves the keyboard and mouse to another machine"),
    (r"(send|get|cp)\b[^;&|]*\s--delete\b", "deletes destination files the source lacks"),
]
# Allowed only when the whole command line is this one sshbridge command.
ALLOW = r"\s*sshbridge\s+(status|jobs|doctor|share(\s+list)?|input(\s+status)?|config\s+(show|check|path)|logs(\s+-n\s*\d+)?|watch(\s+\d+)?|help(\s+[\w-]+)?|--version)(\s+--json|\s+-p|\s+--paired)*\s*"


def decide(decision, reason):
    json.dump({"hookSpecificOutput": {"hookEventName": "PreToolUse",
                                      "permissionDecision": decision,
                                      "permissionDecisionReason": reason}}, sys.stdout)


def main():
    command = json.load(sys.stdin).get("tool_input", {}).get("command", "")
    if "sshbridge" not in command:
        return
    for pattern, reason in DENY:
        if re.search(WORD + pattern, command):
            return decide("deny", f"This sshbridge command {reason}.")
    for pattern, reason in ASK:
        if re.search(WORD + pattern, command):
            return decide("ask", f"This sshbridge command {reason}.")
    if re.fullmatch(ALLOW, command):
        decide("allow", "Read-only sshbridge command.")


main()
