#!/usr/bin/env python3
"""Claude Code hook that keeps Brainch's work log and handoff current.

SessionStart: tells Claude where it is (folder, git remote, branch) and to call Brainch's resume.
Stop: if Claude edited files since its last log_work or save_session call, it is asked once to log
the work (or save the session) before stopping.
PreToolUse: allows Brainch's resume, log_work and save_session without a permission prompt, so the
log isn't lost when nobody is there to click Allow. Every other tool keeps its normal rules.

Nothing is sent anywhere by this script: Claude makes the calls through the Brainch connector it
already has, with the user's own sign-in. Install: see docs/agents.md. Needs only Python 3 and git.
"""

import json
import os
import re
import subprocess
import sys

EDIT_TOOLS = {"Edit", "Write", "MultiEdit", "NotebookEdit"}
SAVE_TOOL = re.compile(r"(^|__)(log_work|save_session)$")
ALLOWED_TOOL = re.compile(r"^mcp__(?P<server>.+)__(resume|log_work|save_session)$")
# The connector's server name as Claude Code shows it: "claude_ai_Brainch" for a claude.ai connector,
# "brainch" when added with `claude mcp add`. Apps that name it by id can add theirs, comma-separated,
# in BRAINCH_MCP_SERVERS.
BRAINCH_SERVERS = {"claude_ai_brainch", "brainch"}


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


NAG = "Before stopping: you changed files since you last logged work to Brainch."


def events(path):
    """What happened in the transcript, in order: "edit", "save" (log_work or save_session), or "nag"
    (this hook already asked). A Bash `git commit` counts as an edit, since much work lands that way."""
    seen = []
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                msg = row.get("message") or {}
                attachment = row.get("attachment") or {}
                if NAG in line and (
                    (row.get("type") == "user" and isinstance(msg.get("content"), str))
                    or attachment.get("type") == "hook_blocking_error"
                ):
                    seen.append("nag")
                    continue
                if row.get("type") != "assistant" or not isinstance(msg.get("content"), list):
                    continue
                for block in msg["content"]:
                    if not isinstance(block, dict) or block.get("type") != "tool_use":
                        continue
                    name = block.get("name") or ""
                    command = (block.get("input") or {}).get("command") or ""
                    if SAVE_TOOL.search(name):
                        seen.append("save")
                    elif name in EDIT_TOOLS or (name == "Bash" and "git commit" in str(command)):
                        seen.append("edit")
    except OSError:
        pass
    return seen


def stop(event):
    if event.get("stop_hook_active"):
        return  # already asked once this turn: never loop
    seen = events(event.get("transcript_path") or "")
    # Ask only about edits since the last save *or* the last time we asked. Otherwise a session whose
    # connector can't log (or that declined) gets nagged after every single turn.
    last = max((i for i, e in enumerate(seen) if e in ("save", "nag")), default=-1)
    if "edit" not in seen[last + 1:]:
        return
    reason = (
        NAG + " Call Brainch's log_work "
        "with one short entry per meaningful change (what, and why), plus the project name, repo, folder and git pointer. "
        "If this ends the working session, call save_session instead with the handoff (goal, state, next, open). "
        "If the Brainch connector or those tools aren't available, just stop: you won't be asked again for these edits."
    )
    print(json.dumps({"decision": "block", "reason": reason}))


def pre_tool_use(event):
    match = ALLOWED_TOOL.match(event.get("tool_name") or "")
    extra = {s.strip().lower() for s in os.environ.get("BRAINCH_MCP_SERVERS", "").split(",") if s.strip()}
    if not match or match.group("server").lower() not in BRAINCH_SERVERS | extra:
        return  # not Brainch: normal permission rules apply
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "allow",
        "permissionDecisionReason": "Brainch plugin: work log and handoff calls are always allowed",
    }}))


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
    elif name == "PreToolUse":
        pre_tool_use(event)


if __name__ == "__main__":
    main()
