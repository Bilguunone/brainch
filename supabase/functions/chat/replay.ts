// A finished reply, re-sent as the same event stream without calling the model or any tool.
// Used when a client repeats a request id it already sent (lost `done`, app relaunch, flaky
// network): nothing is written twice. Pure, so it's unit tested.

export type StoredUser = { id: string; request_id: string | null; attachments: unknown };
export type StoredReply = {
  id: string;
  text: string;
  status: string;
  tools: { id?: string; name: string; label: string; ok: boolean }[];
  memories: unknown[];
  usage: unknown;
  error_code: string | null;
  request_id: string | null;
};

export const ERROR_MESSAGES: Record<string, string> = {
  refused: "Claude declined to answer that.",
  model_busy: "Claude is busy right now. Try again in a minute.",
  model_error: "Claude couldn't answer. Try again.",
  unauthorized: "Sign in again",
  server_error: "Something went wrong. Try again.",
  timeout: "That took too long, so it stopped. Try asking again.",
};

export function replayEvents(
  conv: { id: string; title: string },
  user: StoredUser,
  reply: StoredReply,
  refs: unknown,
  actions: unknown,
): [string, unknown][] {
  const out: [string, unknown][] = [[
    "start",
    {
      conversation_id: conv.id, title: conv.title, user_message_id: user.id, attachments: user.attachments ?? [],
      request_id: reply.request_id ?? user.request_id, replayed: true,
    },
  ]];
  reply.tools.forEach((t, i) => {
    out.push(["tool", { id: t.id ?? `replay-${i}`, name: t.name, label: t.label, state: t.ok ? "done" : "error" }]);
  });
  for (const m of reply.memories ?? []) out.push(["memories", m]);
  out.push(["references", refs]);
  if (reply.text) out.push(["text", { delta: reply.text }]);
  out.push(["actions", { actions }]);
  if (reply.error_code) out.push(["error", { code: reply.error_code, message: ERROR_MESSAGES[reply.error_code] ?? ERROR_MESSAGES.server_error }]);
  out.push(["done", { assistant_message_id: reply.id, status: reply.status, usage: reply.usage, replayed: true }]);
  return out;
}

export function sse(name: string, data: unknown): string {
  return `event: ${name}\ndata: ${JSON.stringify(data)}\n\n`;
}

// Parses a stream back into events (fixtures and tests).
export function parseSse(text: string): [string, unknown][] {
  return text.split("\n\n").map((chunk) => chunk.trim()).filter(Boolean).map((chunk) => {
    const name = chunk.match(/^event: (.+)$/m)?.[1] ?? "message";
    const data = chunk.match(/^data: (.+)$/m)?.[1] ?? "null";
    return [name, JSON.parse(data)] as [string, unknown];
  });
}
