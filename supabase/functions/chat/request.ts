// What a chat request asks for, and what to do when its request id was seen before. Pure, so the
// duplicate-send, lost-stream and regenerate rules are unit tested without a model or a database.

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export const isUuid = (v: unknown): v is string => typeof v === "string" && UUID.test(v);

export type ChatRequest = {
  message: string;
  conversationId: string | null;
  requestId: string | null; // optional: old clients don't send one
  regenerate: string | null; // a user message id to answer again
};

export class RequestError extends Error {
  constructor(readonly code: string, message: string) {
    super(message);
  }
}

export function parseRequest(body: Record<string, unknown>, maxMessage: number): ChatRequest {
  const message = typeof body.message === "string" ? body.message.trim() : "";
  if (message.length > maxMessage) throw new RequestError("message_too_long", `Messages can be up to ${maxMessage} characters`);
  const conversationId = body.conversation_id ?? null;
  if (conversationId !== null && !isUuid(conversationId)) throw new RequestError("bad_request", "conversation_id must be a uuid");
  const requestId = body.request_id ?? null;
  if (requestId !== null && !isUuid(requestId)) throw new RequestError("bad_request", "request_id must be a uuid");
  const regenerate = body.regenerate ?? null;
  if (regenerate !== null) {
    if (!isUuid(regenerate)) throw new RequestError("bad_request", "regenerate must be a user message id");
    if (!conversationId) throw new RequestError("bad_request", "regenerate needs conversation_id");
    if (message || (Array.isArray(body.attachments) && body.attachments.length)) {
      throw new RequestError("bad_request", "regenerate answers an earlier message again: send no message or attachments");
    }
  }
  return { message, conversationId: conversationId as string | null, requestId: requestId as string | null, regenerate: regenerate as string | null };
}

// A request id the server already has.
//   user row  - a send with this id was stored (sends put the id on the user message)
//   reply row - a regenerate with this id was stored (regenerates put it on the new reply)
export type Seen = {
  conversationMatches: boolean;
  hasReply: boolean; // the stored send has a reply (not replaced), or the row is itself a reply
  busy: boolean; // the conversation is answering right now
};

export type Plan = "replay" | "in_progress" | "resume" | "conflict";

// Same id again never writes twice:
//   replay      - the reply is stored: re-send it from the database, no model call, no tools
//   in_progress - still answering: 409, the client reads history or retries later
//   resume      - the send was stored but its reply never was (the function died): answer it now,
//                 without storing the message again; saves stay blocked if any already happened
//   conflict    - the id belongs to another conversation: a client bug, refuse
export function planSeen(s: Seen): Plan {
  if (!s.conversationMatches) return "conflict";
  if (s.hasReply) return "replay";
  if (s.busy) return "in_progress";
  return "resume";
}

// The message to answer again on regenerate must be the conversation's latest user message, so the
// transcript only ever grows at its end (cached prompts and preserved thinking need that).
export function canRegenerate(targetSeq: number, latestUserSeq: number | null): boolean {
  return latestUserSeq !== null && targetSeq === latestUserSeq;
}

// Text for the model when it tries to save again on a message whose memories were already saved.
export function savesBlockedNote(count: number): string | null {
  if (count <= 0) return null;
  return `Memories from this message were already saved (${count} ${count === 1 ? "save" : "saves"}). Nothing new was saved; don't try again, and tell the user they're already in Brainch.`;
}
