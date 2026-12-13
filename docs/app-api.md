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
