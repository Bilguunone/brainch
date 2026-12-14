# Brainch

Brainch is a personal memory graph that you can see and edit in a native Mac and iOS app, and that AI agents like Claude and ChatGPT can read and update through an MCP connector.

This repo holds the **backend**: a Supabase Postgres schema (the memory engine) and two edge functions, the MCP server and the in-app chat.

## The engine in one picture

```
 you / Claude / ChatGPT / importers
              │  propose (one door for every write)
              ▼
 SOURCES ── raw words, immutable. Every memory quotes one verbatim.
              │  grounding + "never more confident, never less private" checks
              ▼
 CLAIMS ─── entity + predicate + typed value + validity + confidence + sensitivity + quote + actor
              │  agents' claims wait as `pending` (= the Inbox) until you keep them
              ▼
 ENTITIES ─ people, projects, places, things, you. The graph.
```

* **Append-only.** Nothing is overwritten. Changes are `supersede` or `retract`, so "what did I believe in March" is a query (`claims_as_of`).
* **Provenance.** Every claim and event records who made it: `user`, or `agent:<oauth client id>`.
* **Trust policy.** Your own writes land directly. Every agent write goes to the Inbox. Agents can't approve their own proposals.
* **Curated predicates** (`lives_in`, `works_at`, `status`, `decided`, `prefers`…) with types, single- or multi-valued, and a staleness window. `note` covers everything else.
* **Agent ceiling.** OAuth client tokens only ever see `normal`-sensitivity rows, enforced by RLS.

Design doc: [Brainch memory engine v1](https://claude.ai/artifact/VnNm3RT76BtVhwqRGZd8iP).

## Layout

| Path | What |
|---|---|
| `supabase/migrations/…_core.sql` | the 7 tables, indexes, RLS |
| `supabase/migrations/…_functions.sql` | `propose`, `review`, `search_claims`, `get_entity`, `claim_history`, `claims_as_of`, stale/conflict views |
| `supabase/migrations/…_predicates.sql` | starter predicate vocabulary |
| `supabase/migrations/…_app_home.sql` | what the app calls: `home_stats`, `claim_checks`, `inbox_cards`, `confirm_claims`, `retire_claims` ([docs/app-api.md](docs/app-api.md)) |
| `supabase/migrations/…_auto_add.sql` | opt-in Auto-add: `get_settings`, `set_auto_add`, `auto_added`; agent writes land without the Inbox, sensitivity unchanged |
| `supabase/migrations/…_accounts_and_limits.sql` | new-user setup, `delete_account`, the agent ceiling on project links, per-user rate limits |
| `supabase/functions/mcp/` | the MCP server: memory tools (`search`, `get_entity`, `propose`, `history`, `open_questions`, `what_changed`) and project tools (`resume`, `log_work`, `save_session`, `project_doc`) ([docs/agents.md](docs/agents.md)) |
| `supabase/migrations/…_projects_and_smart_retrieval.sql` | project items, locators, work log, handoffs, "affects" tags, `what_changed` ([docs/projects-api.md](docs/projects-api.md)) |
| `scripts/claude-code/` | a Claude Code hook that keeps the work log and handoff current |
| `supabase/migrations/…_chat.sql` | in-app chat: conversations, messages, attachments, and the chat agent's header that makes it an agent |
| `supabase/functions/chat/` | the in-app chat agent: streams a reply from Claude, with the same memory tools as MCP ([docs/chat-api.md](docs/chat-api.md)) |
| `supabase/functions/_shared/` | the memory, project and enrichment operations both functions use |
| `tests/` | engine tests against plain Postgres + pgvector |

## Run the tests

Needs Postgres 16 with pgvector:

```bash
tests/run_local.sh                                  # uses `sudo -u postgres psql`
PSQL="psql -h localhost -U postgres" tests/run_local.sh
```

CI runs the same thing, plus `deno check` on both edge functions and `deno test supabase/functions/chat/`.

## Deploy

See [docs/setup.md](docs/setup.md).

## Rules for this repo

It's public. No keys, no `.env`, and **no real memories**: fixtures and tests use fictional people only.
