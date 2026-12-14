#!/usr/bin/env python3
"""Claude Code hook that keeps Brainch's work log and handoff current.

SessionStart: tells Claude where it is (folder, git remote, branch) and to call Brainch's resume.
Stop: if Claude edited files since its last log_work or save_session call, it is asked once to log
the work (or save the session) before stopping. Nothing is sent anywhere by this script: Claude
makes the calls through the Brainch connector it already has, with the user's own sign-in.

Install: see docs/agents.md. Needs only Python 3 and git.
"""

import json
import re
import subprocess
import sys

EDIT_TOOLS = {"Edit", "Write", "MultiEdit", "NotebookEdit"}
SAVE_TOOL = re.compile(r"(^|__)(log_work|save_session)$")


def git(cwd, *args):
    try:
        out = subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True, timeout=3)
        return out.stdout.strip() if out.returncode == 0 else ""
    except Exception:
        return ""


def session_start(event):
    cwd = event.get("cwd") or ""
    remote = git(cwd, "remote", "get-url", "origin")
    branch = git(cwd, "rev-parse", "--abbrev-ref", "HEAD")
    commit = git(cwd, "rev-parse", "--short", "HEAD")
    where = f"folder {cwd}" + (f", git remote {remote}" if remote else "") + (f", branch {branch} at {commit}" if branch else "")
    context = (
        f"Brainch: this session is in {where}. If the Brainch connector is available, call its resume tool "
        "with that repo and folder before starting work, so you pick up where the last session left off "
        "(in any app). Call log_work after each meaningful change, with why, and save_session before you "
        "finish. If Brainch isn't connected, ignore this."
    )
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": context}}))


def tool_calls(path):
    """Tool names Claude called, in order."""
    names = []
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                msg = row.get("message") or {}
                if row.get("type") != "assistant" or not isinstance(msg.get("content"), list):
                    continue
                for block in msg["content"]:
                    if isinstance(block, dict) and block.get("type") == "tool_use":
                        names.append(block.get("name") or "")
    except OSError:
        pass
    return names


def stop(event):
    if event.get("stop_hook_active"):
        return  # already asked once this turn: never loop
    names = tool_calls(event.get("transcript_path") or "")
    last_save = max((i for i, n in enumerate(names) if SAVE_TOOL.search(n)), default=-1)
    if not any(n in EDIT_TOOLS for n in names[last_save + 1:]):
        return
    reason = (
        "Before stopping: you changed files since you last logged work to Brainch. Call Brainch's log_work "
        "with one short entry per meaningful change (what, and why), plus the repo, folder and git pointer. "
        "If this ends the working session, call save_session instead with the handoff (goal, state, next, open). "
        "If the Brainch connector isn't available, just stop."
    )
    print(json.dumps({"decision": "block", "reason": reason}))


def main():
    try:
        event = json.load(sys.stdin)
    except ValueError:
        return
    name = event.get("hook_event_name")
    if name == "SessionStart":
        session_start(event)
    elif name == "Stop":
        stop(event)


if __name__ == "__main__":
    main()
