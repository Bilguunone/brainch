# Brainch for agents

How Claude, ChatGPT and other agents use Brainch through the MCP connector, and how to make them
use it without being asked.

## What the connector offers

| Tool | Use |
| --- | --- |
| `search` | Memories by meaning and keywords. `queries` searches several hypotheses at once and fuses them. Results include `affects`, what each memory could affect. |
| `get_entity` | One person, project or thing. |
| `what_changed` | What started, stopped or changed before a date, ranked against `about`. For "why is X happening". |
| `propose` | Save memories. They wait in the Inbox unless Auto-add is on. Returns `not_now_warnings` when a project item looks like something already cut. |
| `history`, `open_questions` | A memory's versions; memories that may be out of date. |
| `resume` | Pick a project up cold: its board, latest handoff, work log since, git pointer, related lessons. Finds the project by name, git remote or folder. |
| `log_work` | Append what was just done and why. Lands directly, never in memories. |
| `save_session` | End of a session: handoff, last log entries and memories in one call. |
| `project_doc` | The project as a Markdown context file, generated from Brainch. |

Connectors only ever see Shared memories and Shared projects. The in-app chat also sees Private.

## Three layers of work context

1. **Project items** are memories on the project: `decided`, `hypothesis`, `open_question`,
   `not_now`, `next_step`, plus `goal`, `constraint`, `lesson`. They go through the Inbox like any
   memory, have versions, and age (open questions after 30 days, hypotheses after 45, next steps
   after 21), which puts them in "Might be out of date". Moving an item between statuses is a
   supersede with a reason, so "why did we change X" is its history.
2. **The work log** is every small change and why ("nudged Send 2px, it clipped on the small
   phone"). It lands directly, is never searched as a memory, and keeps the newest 5000 per project.
3. **The handoff** is where things stand: goal, state, next, open, git pointer. The latest one wins;
   the app can undo it (20 versions kept).

An agent learns a project's repo and folder the first time it logs work with the project's name,
so later sessions find it from where they run.

## Making agents use it

An MCP server can't make a model call it. What works, from strongest to weakest:

1. **The Claude Code plugin** (below): automatic.
2. **The connector's own instructions**, which every app that supports MCP reads. They tell the
   model to resume, log, save and propose without being asked.
3. **A line in your app's preferences or custom instructions**:

   > Use Brainch as my memory. Search it before advising me. Save durable facts, preferences,
   > decisions, purchases, symptoms and things I wonder about with propose. When we work on a
   > project, call resume first, log_work as we go, and save_session before we stop.

4. **A Claude skill** with the same words, for apps that support skills:

   ```markdown
   ---
   name: brainch
   description: Use whenever the conversation touches the user's life, preferences, projects or past decisions, and whenever work on a project starts, changes something, or ends.
   ---
   Brainch is the user's memory. Search it before advising. Save durable facts with propose.
   For project work: resume first, log_work after each change with why, save_session before stopping.
   For why-questions: what_changed before the effect started, and search several hypotheses at once.
   ```

## Claude Code plugin

`plugins/brainch` is a Claude Code plugin with three hooks:

- **SessionStart**: tells Claude the folder, git remote and branch, and to call `resume` first.
- **Stop**: if Claude edited files (or ran `git commit`) since its last `log_work` or `save_session`,
  it asks Claude once to log the work before stopping. It asks once per batch of edits, never loops,
  and sends nothing itself; Claude makes the calls with the connector it already has.
- **PreToolUse**: allows Brainch's `resume`, `log_work` and `save_session` without a permission prompt,
  so the log isn't lost when nobody is there to click Allow. Every other tool keeps its normal rules.

Install, in Claude Code:

```
/plugin marketplace add Bilguunone/brainch
/plugin install brainch@brainch
```

The allow hook recognizes the connector as `claude_ai_Brainch` (a claude.ai connector) or `brainch`
(added with `claude mcp add`). If your app names it differently, put that server name in the
`BRAINCH_MCP_SERVERS` environment variable, comma-separated.

The Stop hook costs one extra model step on turns that changed files.

## Project context file in the repo

`project_doc` renders the project in the shape of a product context file: where things stand,
goals and constraints, Decided, Hypotheses, Open questions, Next, Not now with reasons, and the
dated decision log. Brainch is the source of truth; the file is a generated view an agent writes
into the repo (say `Docs/ProductContext.md`). Hand edits to it are overwritten next time, so change
things by telling an agent, which proposes them to Brainch.

To move an existing hand-written context file into Brainch, ask an agent to read it section by
section and propose each item with the section's text as the source. Every item lands in the Inbox;
"Keep all" per card, or turn on Auto-add for the import.

## Save-time "affects" tags

Every new Shared or Private memory gets up to 8 tags for what it could affect ("tall keyboard":
desk posture, wrists, shoulders, back) from a small model (`BRAINCH_ENRICH_MODEL`, default
`claude-haiku-5-5`), one call per write and per batch of 10. Health, money and intimate memories
are never sent; they're marked as done with no tags. `BRAINCH_ENRICH=off` turns it off.

Tag existing memories with the operator sweep, repeated until `remaining` is 0:

```bash
# the secret key (sb_secret_…, from `supabase projects api-keys --reveal`), not the legacy JWT
curl -X POST "$SUPABASE_URL/functions/v1/mcp/backfill?enrich=1&n=10" -H "Authorization: Bearer $SECRET_KEY"
```
