#!/usr/bin/env python3
"""agy PreToolUse hook: refuse blocking waits before run_command executes.

Port of .agents/extensions/role-guard.ts (Pi). Same patterns, same command
position rule, same log file. agy sends the tool call on stdin as JSON and
reads a JSON decision on stdout. Any input it cannot parse is allowed, so a
malformed payload never wedges the agent.
"""
import json
import os
import re
import sys
from datetime import datetime, timezone

LOG_DIR = os.environ.get("HERDR_LOG_DIR") or os.path.join(os.path.expanduser("~"), ".config", "herdr")
ROLE = os.environ.get("HERDR_ROLE") or os.environ.get("AGENT_ROLE") or "agent"

BLOCKED = [
    (re.compile(r"(^|[;&|]\s*|\bdo\s+)(hc|herdr-core)\s+wait\b"), "hc wait / herdr-core wait"),
    (re.compile(r"(^|[;&|]\s*)herdr\s+pane\s+wait\b"), "herdr pane wait"),
    (re.compile(r"(^|[;&|]\s*|\bdo\s+)sleep\s+[0-9]"), "sleep N"),
    (re.compile(r"(^|[;&|]\s*)watch\s+-n"), "watch -n"),
    (re.compile(r"while\s+true\s*;?\s*do"), "while true loop"),
]


def log(line):
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        stamp = datetime.now(timezone.utc).isoformat()
        with open(os.path.join(LOG_DIR, "role-guard.log"), "a", encoding="utf-8") as handle:
            handle.write(f"{stamp} {line}\n")
    except OSError:
        pass  # logging must never break the agent


def decide(payload):
    # Global install: enforce only inside a team pane. agent-runtime exports
    # HERDR_ROLE for every role it launches; plain agy sessions pass through.
    if not (os.environ.get("HERDR_ROLE") or os.environ.get("AGENT_ROLE")):
        return {"decision": "allow"}
    tool_call = payload.get("toolCall") or {}
    if tool_call.get("name") != "run_command":
        return {"decision": "allow"}
    args = tool_call.get("args") or {}
    command = str(args.get("CommandLine") or "")
    if not command:
        return {"decision": "allow"}
    for pattern, what in BLOCKED:
        if pattern.search(command):
            log(f"blocked {ROLE}: {what} :: {command[:160]}")
            return {
                "decision": "deny",
                "reason": (
                    f"Blocked {what}. Work is push-based here: assign the task, end the turn, and let the "
                    "child push its result back to this pane. If you are waiting on a child, stop waiting and "
                    "report what you handed off; the Human asks for the result when it matters."
                ),
            }
    return {"decision": "allow"}


def main():
    try:
        payload = json.load(sys.stdin)
    except (ValueError, OSError):
        print(json.dumps({"decision": "allow"}))
        return 0
    print(json.dumps(decide(payload)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
