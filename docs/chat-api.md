# Chat API

The in-app chat talks to an agent that answers from the user's memories and saves new ones.
One endpoint sends a message and streams the reply. Everything else (listing, reading, renaming
and deleting conversations) is plain table access with the user's session.

The agent follows the same rules as Claude or ChatGPT over MCP:

* It reads **Shared** memories only. Private ones (private, health, financial, intimate) stay
  hidden unless the user attaches one.
* What it saves waits in the **Inbox**, unless Auto-add is on. Deletes always wait.
* The Inbox and history show it as **Brainch chat** (`actor` `agent:brainch-chat`).

## Send a message

`POST /functions/v1/chat` with `Authorization: Bearer <user access token>` and JSON:

```json
{
  "conversation_id": "uuid, or leave out to start a new conversation",
  "message": "What does Wren do these days?",
  "attachments": []
}
```

`message` is up to 8,000 characters. It may be empty when there's at least one attachment.

### Attachments

Up to 8 per message. The app sends a **summary** by default. It adds `text` only when the user
chose to send the whole thing; then the model reads `text` instead of the summary.

| `type` | Fields | Notes |
|---|---|---|
| `memory` | `id` (claim id) | @-mention of one memory. Works for Private ones too, since the user picked it. |
| `topic` | `id` (entity id) | @-mention of a person, project or thing. Brings its brief, Shared facts only. A Private topic returns `attachment_not_found`. |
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
| `start` | `{ conversation_id, title, user_message_id, attachments: [{ id, type, title, ref_id, private }] }` | First. Save `conversation_id` for the next message. |
| `text` | `{ delta }` | Answer text, append as it arrives. |
| `tool` | `{ id, name, label, state }` | `state` is `running`, then `done` or `error`. `label` is ready to show ("Searching memories", "Looking up Wren", "Saving memories"). |
| `memories` | The propose result: `{ source_id, routed, claims: [{ id, op, predicate, text, status }] }` | After each save. `routed` is `inbox`, `landed` or `mixed`; a claim's `status` is `pending` (in the Inbox) or `active` (saved). |
| `error` | `{ code, message }` | Something went wrong mid-reply. `message` is fine to show. |
| `done` | `{ assistant_message_id, status, usage }` | Always last. `status` is `complete`, `stopped` or `error`. |

Closing the connection stops the reply. What was written so far is kept with status `stopped`.

`error` codes during the stream: `refused`, `model_busy`, `model_error`, `unauthorized`, `server_error`.

### Errors before the stream starts

Plain JSON `{ "error": { "code", "message" } }`:

| HTTP | `code` | Meaning |
|---|---|---|
| 400 | `bad_request`, `empty_message`, `message_too_long`, `bad_attachment`, `attachment_too_long`, `too_many_attachments` | Fix the request. |
| 401 | `unauthorized` | Refresh the session and retry. |
| 404 | `not_found` | No such conversation (or not yours). |
| 409 | `busy` | A reply is still streaming in this conversation. |
| 409 | `conversation_full` | 400 messages. Start a new conversation. |
| 422 | `attachment_not_found` | A mentioned memory, topic or source is gone or Private. |
| 429 | `rate_limited` | 10 messages a minute, 300 a day per user. |
| 503 | `not_configured` | The server has no Anthropic API key yet. |

## Conversations: plain table access

Owner-only under RLS, and invisible to every agent (OAuth apps and the chat agent itself).

| Do | Call |
|---|---|
| List | `from("chat_conversations").select("id,title,last_message_at").order("last_message_at", desc)` |
| Read one | `from("chat_messages").select("id,role,text,attachments,tools,memories,status,created_at").eq("conversation_id", id).order("seq")` |
| Rename | `from("chat_conversations").update({ title }).eq("id", id)` |
| Delete | `from("chat_conversations").delete().eq("id", id)` (messages and attachments go with it) |

`chat_messages` rows: `role` `user` or `assistant`; `text` is what to show; user rows carry
`attachments` (same shape as in `start`); assistant rows carry `tools` (`[{ name, label, ok }]`),
`memories` (every propose result of that reply) and `status`. Ignore `api_json`: it's the exact
transcript the server replays to the model.

Delete everything (`delete_account`) removes every conversation too.

## Server settings

| Secret | Default | |
|---|---|---|
| `ANTHROPIC_API_KEY` | none | Required. |
| `BRAINCH_CHAT_MODEL` | `claude-opus-5-5` | Any Claude model id. |
| `BRAINCH_CHAT_EFFORT` | `low` | `low`, `medium` or `high`. |

The supabase free plan ends an edge function after 150 seconds, so a reply that runs long ends
with `status: "stopped"`.
