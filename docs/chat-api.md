# Chat API

The in-app chat talks to an agent that answers from the user's memories and saves new ones.
One endpoint sends a message and streams the reply. Everything else (listing, reading, renaming
and deleting conversations) is plain table access with the user's session.

The agent follows the same write rules as Claude or ChatGPT over MCP, but reads more:

* It reads **all** of the user's memories, Private ones (private, health, financial, intimate)
  included, because it's the user's own app. Connectors over MCP still read Shared only. Those
  memories are sent to the model to answer, like any other context.
* It can't save about **off-limits** topics (see app-api.md). A blocked save fails as a tool error
  and the agent says it wasn't saved.
* What it saves waits in the **Inbox**, unless Auto-add is on. Deletes always wait.
* The Inbox and history show it as **Brainch chat** (`actor` `agent:brainch-chat`).

## Send a message

`POST /functions/v1/chat` with `Authorization: Bearer <user access token>` and JSON:

```json
{
  "conversation_id": "uuid, or leave out to start a new conversation",
  "request_id": "uuid the app makes for this send (optional, recommended)",
  "message": "What does Wren do these days?",
  "attachments": []
}
```

`message` is up to 8,000 characters. It may be empty when there's at least one attachment.
`request_id` makes the send safe to repeat; see [Delivery and recovery](#delivery-and-recovery).
Old clients that leave it out work as before.

To answer the latest message again, send no message or attachments:

```json
{ "conversation_id": "uuid", "request_id": "a new uuid", "regenerate": "the latest user message id" }
```

### Attachments

Up to 8 per message. The app sends a **summary** by default. It adds `text` only when the user
chose to send the whole thing; then the model reads `text` instead of the summary.

| `type` | Fields | Notes |
|---|---|---|
| `memory` | `id` (claim id) | @-mention of one memory. Works for Private ones too, since the user picked it. |
| `topic` | `id` (entity id) | @-mention of a person, project or thing. Brings its brief, Private facts included. |
| `source` | `id` (source id) | A recent source chip (something captured or imported earlier). Keeps its own sensitivity. |
| `link` | `url`, `summary`, `title?`, `text?`, `private?` | `url` must be http(s). |
| `file` | `summary`, `title?`, `text?`, `private?` | |
| `photo` | `summary`, `title?`, `private?` | The app describes the photo; pixels are never sent. |
| `connector` | `provider`, `summary`, `title?`, `url?`, `text?`, `private?` | A recent connector item, e.g. `"provider": "Calendar"`. |

Limits: `summary` up to 4,000 characters, `text` up to 50,000, `title` up to 200.

`private: true` is the attachment's **Private** marker (default Shared). Each attachment becomes
the source of any memory the agent saves from it, and that memory can never be less private than
the attachment. So a memory from a Private photo lands Private, hidden from every agent.

### The reply: server-sent events

`Content-Type: text/event-stream`. Each event is `event: <name>` plus one JSON `data:` line.

| Event | Data | When |
|---|---|---|
| `start` | `{ conversation_id, title, user_message_id, attachments: [{ id, type, title, ref_id, private }], request_id, replaces? }` | First. Save `conversation_id` for the next message. `request_id` echoes the request (`null` if none). `replaces` is set on a regenerate: the reply this one will take the place of. |
| `text` | `{ delta }` | Answer text, append as it arrives. |
| `tool` | `{ id, name, label, state }` | `state` is `running`, then `done` or `error`. `label` is ready to show ("Searching memories", "Looking up Wren", "Saving memories"). |
| `memories` | The propose result: `{ source_id, routed, claims: [{ id, op, predicate, text, status }] }` | After each save. `routed` is `inbox`, `landed` or `mixed`; a claim's `status` is `pending` (in the Inbox) or `active` (saved). |
| `references` | `{ entities: [{ id }], claims: [{ id, entity_id }] }` | The evidence the answer used, most relevant first. Each event is the whole list so far (replace, don't append). Always sent once more just before `done`, with empty arrays when nothing was cited. |
| `actions` | `{ actions: [...] }` | Once, just before `done`. Suggested next steps; see [Actions](#actions). Usually empty. |
| `error` | `{ code, message }` | Something went wrong mid-reply. `message` is fine to show. |
| `done` | `{ assistant_message_id, status, usage }` | Always last. `status` is `complete`, `stopped` or `error`. |

Ignore events you don't know: new ones may be added. `text` deltas always carry the whole answer
in plain text, so a client that shows only `text` misses nothing it needs to read. References and
actions add to the answer; they never replace words in it.

Closing the connection does **not** stop the reply: the server finishes it and stores it, and the
app gets it back by retrying with the same `request_id`. To stop, call
`rpc("chat_stop", { p_conversation: id })` (returns `false` when nothing is running). The reply
ends within about a second, and what was written so far is kept with `status: "stopped"`.

Sample streams, one per case, are in [`docs/fixtures/chat/`](fixtures/chat/): `cited.sse`,
`uncited.sse`, `mixed_writes.sse` (a save that lands and a deletion that waits),
`private_attachment.sse`, `stopped.sse` (a partial reply), `legacy.sse` (no `request_id`),
`regenerate.sse`, `regenerate_failed.sse`, `timeout.sse`, `replay.sse` and `history.json`. The tests in
`supabase/functions/chat/references_test.ts` check them against this contract.

### References

The model reports what it used through a tool. The server keeps an id only when:

* this conversation actually showed it to the model: a lookup returned it, or the user attached it.
  A search hit alone isn't a citation: the model must name it. Nothing is inferred from matching
  words, and neighbours of a cited memory aren't added.
* it's still current (active or waiting in the Inbox). A cited memory's topic is added to
  `entities` when it isn't merged away.

The final list is saved with the reply. Each read of history, and each replay, checks every id
again and drops the ones that no longer pass (retired or merged).
The ids are your graph's own claim and entity ids; resolve them locally. The server knows nothing
about layout.

### Actions

Two types, nothing else:

| `type` | Fields | When |
|---|---|---|
| `open_topic` | `entity_id`, `label` ("Explore Kestrel") | The answer is about a cited Shared topic. At most two. |
| `review_inbox` | `label` ("Review memories") | This reply left memories waiting in the Inbox. |

Actions only navigate. Opening the Inbox shows the usual Keep and Toss; nothing is saved, kept or
deleted by tapping an action, and no action carries a URL. History re-checks `open_topic` targets
the same way as references.

`error` codes during the stream: `refused`, `model_busy`, `model_error`, `unauthorized`, `server_error`,
and `timeout` (the reply hit the time limit; it's stored with `status: "stopped"`).

### Errors before the stream starts

Plain JSON `{ "error": { "code", "message" } }`:

| HTTP | `code` | Meaning |
|---|---|---|
| 400 | `bad_request`, `empty_message`, `message_too_long`, `bad_attachment`, `attachment_too_long`, `too_many_attachments` | Fix the request. |
| 401 | `unauthorized` | Refresh the session and retry. |
| 404 | `not_found` | No such conversation (or not yours). |
| 400 | `bad_request` | Also: `request_id` or `regenerate` isn't a uuid, `regenerate` without `conversation_id`, or `regenerate` with a message or attachments. |
| 404 | `not_found` | `regenerate` names no user message in this conversation. |
| 409 | `busy` | A reply is still streaming in this conversation. |
| 409 | `in_progress` | This `request_id` is still being answered. The error also has `conversation_id` and `user_message_id`. Read history or retry the same request in a few seconds. |
| 409 | `request_id_conflict` | This `request_id` was used in another conversation. Make a new one. |
| 409 | `not_latest` | `regenerate` (or a resumed request) isn't the conversation's latest user message. |
| 409 | `conversation_full` | 400 messages. Start a new conversation. |
| 422 | `attachment_not_found` | A mentioned memory, topic or source is gone. |
| 429 | `rate_limited` | 10 messages a minute, 300 a day per user. |
| 503 | `not_configured` | The server has no Anthropic API key yet. |

## Delivery and recovery

Make one `request_id` per send and keep it until you've seen `done`. Sending the same body with
the same `request_id` again is always safe:

| What the server has | What you get |
|---|---|
| Nothing (the first send never arrived) | A normal answer. |
| The reply | The stored reply as a stream with `"replayed": true` in `start` and `done`. No model call, no tools, no second save, no rate-limit hit. References and actions are re-checked. |
| The message, still being answered | 409 `in_progress`. |
| The message, but its reply was never stored (the function died) | It answers again without storing the message twice. If any memory was already saved from that message, saving again is refused. |

Two copies of the same request at once can't both run tools: the turn lock and a unique
`(user, request_id)` index let only one through; the other gets `in_progress`.

How the app recovers:

* **Disconnect before `start`**: retry with the same `request_id`.
* **Stream cut, or `done` never arrived**: retry with the same `request_id`. You get the finished
  reply, or `in_progress` while it's still running (retry after a few seconds, or read history).
* **Stop**: call `chat_stop`, then close the connection. The partial reply is stored with
  `status: "stopped"`. Retrying that `request_id` replays the partial reply; to get a full answer,
  regenerate. (Before this release, closing the connection was Stop. Old builds that only close
  the connection now get the whole answer saved in history instead.)
* **Timeout**: the server stops a reply after about 140 seconds, saves it with `status: "stopped"`
  and sends `error` `timeout`. The turn lock clears after 180 seconds even if the function died.
* **App relaunch**: read history. A user message with no reply after it was interrupted: retry it
  with its `request_id` (it's in history), or regenerate.

### Saying yes to a proposed memory

When the agent offers to save something ("Should I save 'Ash is my partner'?") and the user says
yes, the agent saves from a `confirmation` source: its previous reply plus the user's answer. The
memory quotes the exact words the user agreed to, and the Inbox shows the source as
"Confirmed in chat". It can be no less private than the strictest attachment in the conversation
or the strictest memory the agent looked up in it, so a reply built on a Private memory can't be
saved as Shared.
The agent is told to treat guesses as guesses (confidence `inferred`, and to ask before saving
one), and that romantic and family relationships are Private unless the user says otherwise.

### Regenerate

`regenerate` answers the latest user message again with a new `request_id`. The message and its
attachments are reused, never sent again. When the new reply finishes (`complete`), it takes the
old one's place and history stops showing the old one. If it stops or fails, the old reply stays
and the failed attempt is hidden. Memories are never saved twice: if anything was saved while
answering that message before (including a deletion proposal), saving is refused this time and the
model says so. Only the latest message can be regenerated, so the conversation only grows at its
end.

## Private attachments

* The agent reads Private memories anyway, so attaching one mainly points it at that memory. A
  memory saved from a Private attachment (or a topic whose brief shows Private memories) lands at
  least that private.
* The attachment stays in that conversation, so later turns can still use it.
* Taking it back scrubs it. When the user deletes the attachment
  (`from("chat_attachments").delete().eq("id", attachmentId)`), or retires the memory it points to,
  the server clears its stored copy, replaces its block in the model's transcript with a "removed"
  marker, and marks it `removed: true` in that message's `attachments`. References to it drop out
  of history right away, and later turns can't read or save from the attachment. This works for every
  attachment type, Shared or Private.
* What it doesn't undo: words the model already wrote in its own replies, and memories already
  saved from the attachment (those are ordinary memories; retire them like any other).
* Attachments send a summary by default; `text` only when the user chose to send all of it.
  Photos are always a description; pixels are never needed.

## Conversations: plain table access

Owner-only under RLS, and invisible to every agent (OAuth apps and the chat agent itself).

| Do | Call |
|---|---|
| List | `from("chat_conversations").select("id,title,last_message_at").order("last_message_at", desc)` |
| Read one (recommended) | `rpc("chat_history", { p_conversation: id, p_limit: 100, p_before_seq: null })` |
| Read one (old query, still works) | `from("chat_messages").select("id,role,text,attachments,tools,memories,status,created_at").eq("conversation_id", id).order("seq")` |
| Rename | `from("chat_conversations").update({ title }).eq("id", id)` |
| Delete | `from("chat_conversations").delete().eq("id", id)` (messages and attachments go with it) |

`chat_history(p_conversation, p_limit = 100, p_before_seq = null)` returns up to `p_limit` (max
200) messages, newest page first, each page oldest first. For the page before, pass the smallest
`seq` you have as `p_before_seq`. Replaced replies are left out. Another user's conversation, or a
call from any agent, returns `[]`. Each row (see `fixtures/chat/history.json`):

`id, seq, role, text, status, request_id, reply_to, attachments, tools, memories, references,
actions, error_code, created_at`

`role` is `user` or `assistant`; `text` is what to show; user rows carry `attachments` (same shape
as in `start`) and their `request_id`; assistant rows carry `reply_to` (the user message),
`tools` (`[{ id, name, label, ok }]`), `memories` (each save, as in the `memories` event),
`references` and `actions` (re-checked on every read) and `error_code` when `status` is `error`.

The old direct query keeps working, but it shows replaced replies too and its references aren't
re-checked. The raw transcript, tool output, reasoning and retrieval candidates are never readable
by the app: only the chat function writes messages.

Delete everything (`delete_account`) removes every conversation too.

## Server settings

| Secret | Default | |
|---|---|---|
| `ANTHROPIC_API_KEY` | none | Required. |
| `BRAINCH_CHAT_MODEL` | `claude-opus-5-5` | Any Claude model id. |
| `BRAINCH_CHAT_EFFORT` | `low` | `low`, `medium` or `high`. |

The supabase free plan ends an edge function after 150 seconds, so a reply that runs long ends
with `status: "stopped"`.

The function also uses `SUPABASE_SERVICE_ROLE_KEY`, which Supabase sets for every edge function.

## Rollout and rollback

Order matters, because the last migration closes message writes to clients:

1. `supabase db push` up to `20261214000012_chat_references.sql`: new columns, `chat_history`,
   the reference checks. Additive; the old function keeps working.
2. Deploy the `chat` function (it writes with the service role, so it works before and after step 3).
3. `supabase db push` for `20261214000013_chat_lockdown.sql` and
   `20261214000014_chat_stop_and_revoke.sql`: clients can no longer read
   `api_json` or write messages. Every column the old history query reads stays readable.
4. Ship the app changes whenever; old app builds keep working at every step.

Rollback, in reverse: re-grant (`grant select, insert, update on chat_messages to authenticated;
grant insert, update on chat_attachments to authenticated;`) before redeploying an older function,
because the old function writes with the user's token. The columns and `chat_history` from step 1
can stay; old code ignores them. Migration 14 is additive too (a column, `chat_stop`, scrub
triggers); an older function simply ignores Stop requests.
