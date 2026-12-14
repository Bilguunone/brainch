# Projects API

Everything the app needs for projects, project items, the work log, handoffs and the generated
context file. Each call is one `supabase.rpc(name, params)` with the user's session unless it says
HTTP. The app sees Private projects too; connectors see only Shared ones.

Words used below:

- **Project item**: a memory on a project whose predicate is a status: `decided`, `hypothesis`,
  `open_question`, `not_now`, `next_step`. Also shown with them: `goal`, `constraint`, `status`,
  `lesson`, `deadline`.
- **Work log**: small notes of what an agent did and why. Not memories, never in the Inbox.
- **Handoff**: where things stand, written at the end of a session. Latest one wins; undoable.

Suggested labels: `decided` Decided, `hypothesis` Hypothesis, `open_question` Open, `not_now` Not now,
`next_step` Next, `lesson` Lesson, `wonders` Wondering.

---

## 1. Projects list

`list_projects(p_limit int = 50)` → array, most recently worked on first.

```json
[
  {
    "id": "5f0c…",
    "name": "Tern",
    "aliases": [],
    "pinned": true,
    "status": "active",
    "last_work_at": "2026-12-14T11:02:00Z",
    "log_entries": 42,
    "handoff_at": "2026-12-14T11:05:00Z",
    "open_count": 3,
    "locations": [{ "kind": "repo", "value": "github.com/ann/tern" }, { "kind": "folder", "value": "/users/ann/code/tern" }]
  }
]
```

`status` is the project's `status` memory (`idea`, `active`, `paused`, `done`, `dropped`) or null.
`last_work_at` is null for a project nobody has logged work on.

## 2. Project detail

`resume_project(p_project text, p_repo text = null, p_folder text = null, p_log_limit int = 30)`.
Pass the project's id (or name) as `p_project`.

```json
{
  "found": true,
  "matched_by": "name",
  "board": { "…": "see 2a" },
  "handoff": {
    "at": "2026-12-14T11:05:00Z",
    "by": "Claude",
    "goal": "Polish the chat screen",
    "state": "Composer done, header still rough",
    "next": "Fix the header on small phones",
    "open": ["Blur or solid header?"],
    "git": { "repo": "github.com/ann/tern", "branch": "chat-polish", "commit": "a1b2c3d" }
  },
  "log_since_handoff": [ { "…": "see 4" } ],
  "log_before_handoff": [ { "…": "last 10 before the handoff" } ],
  "git": { "repo": "github.com/ann/tern", "branch": "chat-polish", "commit": "a1b2c3d" },
  "locations": [{ "kind": "repo", "value": "github.com/ann/tern" }]
}
```

`handoff` is null when no agent has saved one. Not found returns
`{ "found": false, "matched_by": "none", "candidates": null, "projects": [ …list_projects… ] }`.

### 2a. Board

Also on its own, with a longer decision log: `project_board(p_project uuid, p_log_limit int = 40)`.

```json
{
  "project": { "id": "5f0c…", "name": "Tern", "line": "Tern: a tiny chat app.", "pinned_brief": null },
  "decided": [
    { "id": "c1…", "status": "decided", "text": "The header is solid.", "since": "2026-12-02",
      "reason": "five of five picked it", "confidence": "confirmed", "aging": false }
  ],
  "hypotheses": [
    { "id": "c2…", "status": "hypothesis", "text": "People want stickers. Test: ask five people.", "since": "2026-10-20",
      "reason": null, "confidence": "inferred", "aging": true }
  ],
  "open": [],
  "next": [],
  "not_now": [
    { "id": "c3…", "status": "not_now", "text": "Not now: a theme picker.", "since": "2026-12-01",
      "reason": "nobody asked for it", "confidence": "confirmed", "aging": false }
  ],
  "context": [],
  "decision_log": [
    { "on": "2026-12-02", "claim_id": "c1…", "change": "moved", "from": "hypothesis", "status": "decided",
      "text": "The header is solid.", "reason": "five of five picked it" },
    { "on": "2026-12-01", "claim_id": "c3…", "change": "added", "from": null, "status": "not_now",
      "text": "Not now: a theme picker.", "reason": "nobody asked for it" }
  ]
}
```

- Items are memories on the project itself or tagged to it. Pending ones (still in the Inbox) are not
  on the board.
- `aging: true` = past its check-by date: open questions after 30 days, hypotheses after 45 (the
  "untested" flag), next steps after 21. Decided and Not now never age. "Still true"
  (`confirm_claims([id])`) resets it.
- `decision_log.change`: `added`, `moved` (status changed; `from` is the old one), `revised` (same
  status, new wording) or `dropped` (retired; `status` is what it was).

## 3. Item history

`claim_history(p_claim uuid)`. Every version of one item, oldest first, so a move from Hypothesis
to Decided to Not now is one list.

```json
{
  "versions": [
    { "id": "c2…", "op": "assert", "status": "superseded", "predicate": "hypothesis", "text": "Bet: people want a solid header.",
      "writer": "Claude", "actor": "agent:…", "client": "mcp", "quote": "people want a solid header",
      "valid_from": null, "valid_to": "2026-12-02", "created_at": "…", "decided_at": "…" },
    { "id": "c1…", "op": "supersede", "status": "active", "predicate": "decided", "text": "The header is solid.",
      "writer": "You", "actor": "user", "client": "app", "quote": "everyone picked the solid header",
      "valid_from": null, "valid_to": null, "created_at": "…", "decided_at": "…" }
  ],
  "events": [
    { "at": "…", "op": "propose", "writer": "You", "actor": "user", "client": "app", "claim_id": "c1…", "reason": "five of five picked it" }
  ]
}
```

New fields: `predicate` and `writer` on versions, `writer` on events.

## 4. Work log

Read straight from the table (row-level security keeps it to the user):

```swift
supabase.from("work_log").select().eq("project_id", id).order("id", ascending: false).limit(50)
```

```json
{ "id": 812, "project_id": "5f0c…", "at": "2026-12-14T10:58:00Z", "actor": "agent:…", "client": "mcp",
  "kind": "change", "text": "Moved the Send button down 2px", "why": "it clipped on the small phone",
  "files": ["Chat/Composer.swift"], "git": { "branch": "chat-polish", "commit": "a1b2c3d" }, "session": "s1" }
```

`kind`: `change`, `decision`, `attempt`, `fix`, `note`, `question`. `resume_project` returns the same
entries with `by` (a writer label) instead of `actor`/`client`.

Delete: `delete_work_log(p_ids bigint[])` → number deleted.

## 5. Handoffs

Current one: `resume_project(...).handoff`. All versions (newest first, the last 20 are kept):

```swift
supabase.from("handoffs").select().eq("project_id", id).order("id", ascending: false)
```

Rows have `id, at, actor, client, goal, state, next, open, git, session, log_id, undone_at`. The
current one is the newest with `undone_at` null.

Undo: `undo_handoff(p_project uuid)` →

```json
{ "undone": 31, "current": { "id": 30, "goal": "…", "state": "…", "next": "…", "open": [], "git": null, "…": "…" } }
```

`current` is null when nothing is left. Errors with "nothing to undo" when there is no handoff.

## 6. Adding and moving items

All through `propose(p_source, p_ops, p_client)` as the user (lands directly). `entity` is the project.

Add one:

```json
{
  "p_source": { "body": "Not now: a theme picker. Nobody asked for it." },
  "p_ops": [{ "entity": { "id": "5f0c…" }, "predicate": "not_now", "value": "theme picker",
              "text": "Not now: a theme picker.", "quote": "Not now: a theme picker.", "reason": "Nobody asked for it" }],
  "p_client": "app"
}
```

Move one (Hypothesis → Decided, Decided → Not now, Open → Decided…): supersede the current item with
the new predicate. Text must share a word with the quote, and the source body must contain the quote.

```json
{
  "p_source": { "body": "Decided: the header is solid. Five of five picked it." },
  "p_ops": [{ "op": "supersede", "target_id": "c2…", "predicate": "decided", "value": "solid header",
              "text": "The header is solid.", "quote": "the header is solid", "reason": "Five of five picked it" }],
  "p_client": "app"
}
```

A move can only go between the five statuses above. Drop an item: `retire_claims([id], reason)`.
Edit wording: supersede with the same predicate.

## 7. Inbox cards

`inbox_cards(p_limit int = 20)` gains, on each claim:

```json
{
  "id": "c9…", "op": "assert", "predicate": "next_step", "text": "Add a chat bubble theme picker.",
  "reason": "user asked in chat",
  "project_item": true,
  "replaces": { "id": "c2…", "text": "Bet: …", "predicate": "hypothesis" },
  "not_now": [{ "claim_id": "c3…", "text": "Not now: a theme picker.", "reason": "nobody asked for it", "since": "2026-12-01" }],
  "…": "the existing fields"
}
```

- `reason`: why the agent proposed it.
- `project_item`: true for Decided / Hypothesis / Open / Not now / Next on a project.
- `replaces.predicate`: for a move, the old status, so the card can say "Hypothesis → Decided".
- `not_now`: Not now items this looks like (null when not checked, `[]` when nothing matched). Show
  "You cut this on Dec 1: nobody asked for it" before Keep.

New predicates that can show up in cards: `hypothesis`, `open_question`, `not_now`, `next_step`,
`lesson`, `wonders`.

## 8. Aging and untested items

`claim_checks(p_limit)` already lists project items past their check-by date as `kind: "stale"`,
with `entity_id` the project and `predicate` the status. An aging `hypothesis` is the untested one:
show its text (the agent writes "Test: …" into it) and offer Decided, Not now, or Still true.

## 9. Generated context file (HTTP)

`GET /functions/v1/mcp/project-doc?project=<id or name>` with the user's token →

```json
{ "project": { "id": "5f0c…", "name": "Tern", "line": "…", "pinned_brief": null },
  "markdown": "# Tern context\n\nGenerated by Brainch on 2026-12-14. …" }
```

404 `{ "error": "project not found", "found": false, … }` when nothing matches. Sections: Where things
stand, Goals and constraints, Decided, Hypotheses, Open questions, Next, Not now (table with why),
Decision log (date, change, reason). Aging items are marked "Aging: still true?". Share or export the
string as is.

## 10. Where a project lives

`set_project_locators(p_project uuid, p_repos text[], p_folders text[])` replaces them and returns the
new list `[{ "kind": "repo", "value": "github.com/ann/tern" }]`. Repos are normalized
(`git@github.com:Ann/tern.git` → `github.com/ann/tern`), folders lowercased. Agents learn these on
their own the first time they log work; this is for fixing a wrong one.

## 11. What changed

`what_changed(p_before date = today, p_days int = 365, p_embedding text = null, p_project uuid = null, p_limit int = 30)`:

```json
{ "window": { "from": "2025-12-14", "to": "2026-12-14" },
  "changes": [{ "change": "started", "on": "2026-04-10", "claim_id": "…", "about": "me", "predicate": "owns",
                "text": "Bought a tall mechanical keyboard.", "affects": ["desk posture", "wrists", "back"],
                "confidence": "confirmed", "sensitivity": "normal", "relevance": null }] }
```

Without an embedding, rows are ranked by kind of fact, then newest first (`relevance` null). The
agents pass one; the app can use this for a plain "what changed this year" view.

## 12. Search

`search_claims` rows gain `affects text[]`: the tags for what a memory could affect. Show them on a
memory's detail as "Could affect: desk posture, wrists, back" if wanted. After the app writes memories,
`POST /functions/v1/mcp/backfill` also tags them; its response gains `tagged`.
