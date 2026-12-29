#!/usr/bin/env python3
"""PreToolUse hook: run every Bash command Claude issues inside its own capped systemd scope,
so a runaway build/test is killed on its own instead of throttling Claude sessions or the Pi.
Bypass sessions are approved here. HAPI starts claude in "default" mode and answers the permission
prompts itself, so its commands are wrapped too, but the decision is left to HAPI. Other sessions
fall back to the aggregate cgroup caps. See ~/dotfiles/system/mainframe/PI-RESOURCE-LIMITS.md."""
import json
import os
import re
import shlex
import sys

# A bare `cd` must run in Claude's persistent shell so the working directory sticks.
PLAIN_CD = re.compile(r"^\s*cd(\s+[^;&|<>`$()]*)?\s*$")

LIMITS = [
    "MemoryMax=2400M",
    "MemorySwapMax=256M",
    "CPUQuota=150%",
    "CPUWeight=30",
    "TasksMax=1024",
]
# agents.slice caps all commands together, below what SSH and HAPI need (see the .md).
MARK = "systemd-run --user --scope --quiet --collect --slice=agents.slice"

# Memory-hungry dev commands queue on one host-wide lock instead of running side by side
# (parallel tsc/test/build runs from several agents pushed the Pi into swap and OOM-kills).
HEAVY = re.compile(
    r"(?:^|[;&|(\n]|\b(?:do|then|else)\s)\s*(?:\w+=\S*\s+)*"  # command position, optional VAR=value prefixes
    r"(?:(?:time|nice(?:\s+-n\s*-?\d+)?|npx|bunx|bun\s+x|pnpm\s+exec"
    r"|flock(?:\s+-\S+(?:\s+\d+)?)*\s+\S+)\s+(?:--bun\s+)?)*"
    r"(?:\S*/)?(?:tsc|vitest|playwright|next\s+build|cargo\s+(?:build|test)|vite\s+build"
    r"|docker\s+(?:buildx\s+)?build|bun\s+test"
    r"|(?:bun|npm|pnpm|yarn)\s+(?:run\s+)?(?:build|ci|typecheck|test|check))(?:\s|$|[;&|)])"
)
# -o: servers started by the command must not keep the lock. The time limit ends a command that is stuck
# for lack of memory instead of letting it grind for hours.
HEAVY_LOCK = "flock -o -w 1800 /tmp/pi-heavy.lock timeout -k 15 1500"

def main() -> None:
    try:
        event = json.load(sys.stdin)
    except Exception:
        return
    if event.get("tool_name") != "Bash":
        return
    mode = event.get("permission_mode")
    bypass = mode == "bypassPermissions"
    if not bypass and not (mode == "default" and os.environ.get("HAPI_SESSION_ID")):
        return
    tool_input = dict(event.get("tool_input") or {})
    command = tool_input.get("command")
    if not isinstance(command, str) or not command.strip() or command.lstrip().startswith(MARK):
        return
    if PLAIN_CD.match(command):
        return
    props = " ".join(f"-p {p}" for p in LIMITS)
    lock = f"{HEAVY_LOCK} " if HEAVY.search(command) and "pi-heavy.lock" not in command else ""
    tool_input["command"] = (
        f"{MARK} {props} -- {lock}nice -n 5 \"${{SHELL:-/bin/sh}}\" -c {shlex.quote(command)}"
    )
    output = {"hookEventName": "PreToolUse", "updatedInput": tool_input}
    if bypass:
        output["permissionDecision"] = "allow"
        output["permissionDecisionReason"] = "bypass session; command wrapped in a capped scope"
    json.dump({"hookSpecificOutput": output}, sys.stdout)

if __name__ == "__main__":
    main()
