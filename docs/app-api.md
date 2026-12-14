# App API

Everything the app needs is one Postgres function call (`supabase.rpc(...)`) with the user's
session. Agents (OAuth tokens) can read these too but only ever see `normal` memories, and
cannot confirm, retire or review.

## Read

| Call | Returns |
|---|---|
| `home_stats(p_since timestamptz = 24 h ago)` | One JSON object for the home cards and the privacy ring (below). Pass the time the app was last opened as `p_since`. |
| `claim_checks(p_limit int = 50)` | Rows for "Might be out of date": `kind` (`conflict` or `stale`), `claim_id`, `entity_id`, `subject`, `predicate`, `predicate_label`, `text`, `sensitivity`, `last_confirmed`, `due_on`, `reason` ("Last confirmed March 2025", "Conflicts with: …"), `other_claim_ids`. Conflicts first, then most overdue. |
| `inbox_cards(p_limit int = 20)` | Pending claims, one card per source: `source_id`, `title`, `kind`, `body`, `writer` ("Claude"), `proposed_at`, `claims[]` with `id`, `op`, `entity{id,name,kind}`, `predicate`, `value`, `text`, `quote`, `confidence`, `sensitivity`, `replaces{id,text}` for corrections, `projects[]`. |

`home_stats` shape:

```json
{
  "visibility": { "normal": 0, "private": 0, "financial": 0, "health": 0, "intimate": 0,
                  "total": 0, "visible_to_agents": 0, "private_total": 0 },
  "inbox": { "pending": 0, "cards": 0, "stale": 0, "oldest": null },
  "week": { "new_memories": 0, "top_subject": null,
            "writers": [{ "name": "Claude", "actor": "agent:…", "is_agent": true, "count": 0 }] },
  "checks": { "count": 0, "items": [ /* first 20 claim_checks rows */ ] },
  "since_last_visit": { "since": "…", "new_from_agents": 0, "to_check": 0 },
  "generated_at": "…"
}
```

* `visibility` counts current facts. `normal` is what agents can see; the rest is private.
* `inbox.stale` = pending for more than a week. `cards` = how many Keep/Toss cards.
* `week.new_memories` = facts that landed or were kept in the last 7 days; `writers` says who wrote them (`You`, `Import`, or the OAuth app's name).

## Write

All return a JSON array with one `{ "id", "ok", "error"? }` per id, so one bad item never sinks the rest.

| Call | What it does |
|---|---|
| `review(p_claim_ids uuid[], p_decision 'keep' \| 'toss', p_reason text = null)` | Inbox Keep / Toss. "Keep all" on a card = pass every claim id on it. |
| `confirm_claims(p_claim_ids uuid[], p_reason text = null)` | "Still true": appends a `confirm` event, which restarts the stale clock. |
| `retire_claims(p_claim_ids uuid[], p_reason text = null)` | "Retire": a retraction with its own typed source, so history shows who and why. |
| `propose(p_source jsonb, p_ops jsonb, p_client text)` | Anything the user types. Lands directly for the user. |

After writing from the app, call `POST /functions/v1/mcp/backfill` with the user's token so new
memories get embeddings for semantic search (it returns `{ embedded, remaining }`).

## Accounts

Anyone can sign up: email one-time code (`POST /auth/v1/otp` with `create_user: true`) or Sign in
with Apple once that provider is switched on. A new account starts empty, with its "me" entity
and default settings (Auto-add off) created by a trigger, so the first-run screen can call the
normal read functions straight away.

| Call | Use |
| --- | --- |
| `delete_account(p_confirm text)` | Delete everything. `p_confirm` must be exactly `delete everything`. Removes the auth user and, by cascade, every memory, source, event, setting and connected-app grant. Returns `{ deleted, memories, sources, entities }`. Irreversible. Agents can't call it. |

After it returns, the session is dead: clear the Keychain and go back to sign-in without calling
`/auth/v1/logout`.

## Limits

The MCP endpoint counts calls per user: 120 a minute, 30 `propose` calls a minute and 3,000 a day.
Over a limit, the tool call returns an error the model can read ("Rate limit: …"). `/backfill`
allows 30 calls a minute and returns 429 beyond that. JSON-RPC batches are capped at 20 messages.

## Auto-add

An opt-in setting, off by default. When it's on, an agent's new and corrected memories are kept
right away instead of waiting in the Inbox.

| Call | Use |
| --- | --- |
| `get_settings()` | `{ "auto_add": false, "off_limits": ["Health"] }` for the You screen. |
| `set_auto_add(p_on boolean)` | Turns it on or off; returns the settings. Agents can't call either. |
| `auto_added(p_since timestamptz = start of today UTC, p_limit int = 100)` | The "N added today" line: `{ since, count, items[] }`. |

Each item is `{ id, op, predicate, text, entity{id,name}, sensitivity, status, shared, writer, at }`.
`shared` is `sensitivity = 'normal'`, the only tier agents can read. Undo is `retire_claims` on
the ids, and an undone item then shows `status: "retracted"`.

What still holds when it's on:
- **Sensitivity is unchanged.** Health, financial, intimate and private memories (and predicates
  that default to private, such as `lives_in`) land hidden from agents. The can't-drop rule still
  applies, so an agent can't land something as shared that its source marks sensitive.
- **Retractions from agents still wait in the Inbox.** Removing a memory stays a human decision.
- **A write that can't apply waits instead of failing**, for example a second value for a
  single-value slot. `propose` then returns `routed: "mixed"` and per-claim `status`.
- Undoing an auto-added *correction* retires the new value; the old one stays superseded, so
  restore it by typing it again.

`propose` returns `routed`: `landed`, `inbox` or `mixed`. Every auto-landed claim has an `accept`
event with the agent as actor and client `auto-add`.

## Pins and your own topic summary

| Call | Use |
| --- | --- |
| `set_pinned(p_entity uuid, p_pinned boolean)` | Pins or unpins a topic. Returns `{ id, pinned, pinned_at }`. |
| `set_topic_brief(p_entity uuid, p_brief text)` | Saves the summary you wrote (`entities.pinned_brief`, 4,000 characters at most). Empty or null clears it. Returns `{ id, pinned_brief, updated_at }`. |

Read them off `entities`: add `pinned_at` to the `select` (null = not pinned). Both calls are
yours only: agents and the chat can't pin or write summaries. Connectors read `pinned_brief`
through `get_entity` on Shared topics, so it's the paragraph they see first.

## Off-limits topics

| Call | Use |
| --- | --- |
| `set_off_limits(p_topics text[])` | Replaces the whole list. Trimmed, duplicates (any case) dropped, at most 100 topics of 80 characters. Returns the settings. |

The list comes back in `get_settings().off_limits`. It replaces the device-only list: on first
launch after updating, send the local list once with `set_off_limits`, then read it from the server.

What it blocks: any memory an agent (a connector or the chat) tries to save whose text, topic,
linked topic, project or predicate label has a word starting with an off-limits topic ("health"
catches "healthcare"). The words health, medical, money, finances, sex and intimate also catch
memories classed health, financial or intimate. A hit fails the whole save, and the agent gets
`off_limits: the user marked "Health" off-limits…`. Retractions aren't blocked, and nothing stops
you saving a memory yourself. Memories already saved stay; it doesn't hide them from reads.

## Read log

Every read a connector or the chat makes (search, get_entity, history, open_questions) is logged
with the memories it returned. Kept 180 days. Your own reads aren't logged. Agents can't read it.

| Call | Use |
| --- | --- |
| `connector_reads()` | One row per reader, newest first: `{ actor, client_id, name, last_read_at, reads_7d, reads_total }`. Match `client_id` to the OAuth grant's `client.id` for "last read 2h ago". The chat's row has `client_id: null` and `name: "Brainch chat"`. |
| `memory_reads(p_claim uuid)` or `memory_reads(p_entity uuid)` | Who read one memory, or anything in one topic: `[{ actor, name, count, last_read_at }]`, most reads first. Pass exactly one. |

A connector's log only names memories it could see, so a Private memory never shows as read by
Claude or ChatGPT. Reads made straight against the REST API with a connector's token (not through
the MCP server) aren't logged.

## Embeddings

`claims.embedding` is `vector(384)` from **gte-small** (`Supabase/gte-small`), mean pooled and
L2-normalized. Search queries are embedded on the server with the same model, so anything the app
embeds itself must use exactly this model and settings; vectors from another model (such as
Apple's built-in embedder) can't be compared with these.

The free plan's edge functions get about 2 s of CPU per request, which is not enough to embed
long memories there, so the server path can fail on them. Embedding on the device and writing
the vector is the dependable route. Local gte-small output matches the server's (cosine 1.0 on
spot checks).

The operator backfill (`POST /functions/v1/mcp/backfill?n=5` with the service role key) embeds
a few missing claims per call across all users.
