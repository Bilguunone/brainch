// Brainch chat: POST /functions/v1/chat streams one turn of a conversation with an agent that
// answers from the user's memories and proposes new ones. Server-sent events; contract in
// docs/chat-api.md.
//
// Three database sessions:
//   userDb  - the user's own token: conversations, the turn lock, attachments the user picks,
//             request-id lookups. Row-level security keeps every read to the caller's own rows.
//   agentDb - same token plus `x-brainch-agent: chat`, which the SQL treats as the in-app agent:
//             it reads Private memories too (connectors don't), and its writes go to the Inbox
//             unless Auto-add is on, minus off-limits topics. Every memory tool call
//             and every citation check goes through this one.
//   adminDb - service role, only for chat rows in a conversation userDb has already shown to be the
//             caller's: storing messages and reading the raw transcript, which clients can't read.

import Anthropic from "npm:@anthropic-ai/sdk@1.20.0";
import { createClient } from "npm:@supabase/supabase-js@2";
import { AuthError, isAuthError, type Json, predicates, takeLimits } from "../_shared/memory.ts";
import {
  type AppAttachment, attachmentBlock, InputError, LIMITS, parseAttachments, type ResolvedAttachment, resolveAppSupplied,
  resolveMemory, resolveSource, resolveTopic, type Sensitivity, stricter, strictestOf,
} from "./attachments.ts";
import {
  answerText, chatTools, confirmationBody, echoContent, historyMessages, sealTurn, SYSTEM_PROMPT, toolLabel, userContent,
} from "./prompt.ts";
import {
  type Action, addCitations, buildActions, candidatesFrom, emptyIds, emptyRefs, type Ids, memoriesEvent, mergeIds,
  pendingCount, type References, requestedCitations,
} from "./references.ts";
import { ERROR_MESSAGES, replayEvents, sse as sseText } from "./replay.ts";
import { canRegenerate, type ChatRequest, isUuid, parseRequest, planSeen, RequestError, savesBlockedNote } from "./request.ts";
import { runTool, type SourceText } from "./tools.ts";

type MessageParam = Anthropic.Beta.BetaMessageParam;
type ToolResult = Anthropic.Beta.BetaToolResultBlockParam;
// deno-lint-ignore no-explicit-any
type Db = any;

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SUPABASE_ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
const ANTHROPIC_API_KEY = Deno.env.get("ANTHROPIC_API_KEY");
const MODEL = Deno.env.get("BRAINCH_CHAT_MODEL") ?? "claude-opus-5-5";
const EFFORT = (Deno.env.get("BRAINCH_CHAT_EFFORT") ?? "low") as "low" | "medium" | "high";

const MAX_STEPS = 8; // model calls per turn (each tool round is one)
const MAX_HISTORY_ROWS = 400; // then the app starts a new conversation
const TURN_LOCK_S = 180;
const TURN_DEADLINE_MS = 140_000; // the free plan ends a function at 150 s; stop and save before that
const STOP_POLL_MS = 1_000;
const LIMITS_PER_USER: [string, number, number][] = [["chat", 10, 60], ["chat:day", 300, 86_400]];
// Server-side refusal fallback ("default" routes by refusal category). Only some models take it.
const FALLBACKS = /^claude-(opus-5|fable-5|sonnet-5-5)/.test(MODEL);
const LIVE = ["active", "pending"];

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const SSE_HEADERS = { ...CORS, "Content-Type": "text/event-stream", "Cache-Control": "no-cache", "X-Accel-Buffering": "no" };

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });
}
function fail(status: number, code: string, message: string, extra: Record<string, unknown> = {}) {
  return json({ error: { code, message, ...extra } }, status);
}
function serverError(where: string, e: unknown) {
  console.error(where, (e as Error)?.message ?? e);
  return isAuthError(e as Json) ? fail(401, "unauthorized", "Sign in again") : fail(500, "server_error", "Something went wrong. Try again.");
}

function client(auth: string, agent: boolean) {
  return createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    global: { headers: { Authorization: auth, ...(agent ? { "x-brainch-agent": "chat" } : {}) } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
}
function adminClient() {
  return createClient(SUPABASE_URL, SERVICE_ROLE_KEY!, { auth: { persistSession: false, autoRefreshToken: false } });
}

// The strictest sensitivity among what reads showed the model: the memories and topics they
// returned, plus the status and goal facts printed into topic summary lines, which carry no claim
// id of their own. Fails rather than guessing low, so a save can't come out less private.
async function shownFloor(agentDb: Db, ids: Ids): Promise<Sensitivity> {
  if (!ids.claims.length && !ids.entities.length) return "normal";
  const { data, error } = await agentDb.rpc("shown_sensitivities", { p_claim_ids: ids.claims, p_entity_ids: ids.entities });
  if (error) throw error;
  return strictestOf(data);
}

function titleFrom(message: string, atts: ResolvedAttachment[]) {
  const t = message.replace(/\s+/g, " ").trim() || atts.find((a) => a.title)?.title || "New chat";
  return t.length > 60 ? t.slice(0, 59).trimEnd() + "…" : t;
}

type Usage = { input_tokens: number; output_tokens: number; cache_read_input_tokens: number; cache_creation_input_tokens: number };
type Conv = { id: string; title: string; owner_id: string };
type TranscriptRow = {
  id: string; seq: number; role: "user" | "assistant"; text: string; api_json: string; retrieved: Ids;
  wrote: Json[]; memories: Json[]; attachments: Json[]; replaced_by: string | null;
};
const REPLY_COLUMNS = "id,seq,conversation_id,role,text,status,tools,memories,usage,error_code,request_id,references,actions,reply_to";

// ---------------------------------------------------------------------------
// A request id seen before: replay, wait, resume or refuse. Never a second write.
// ---------------------------------------------------------------------------

type Seen =
  | { kind: "none" }
  | { kind: "respond"; response: Response }
  | { kind: "resume"; userRowId: string; conversationId: string };

async function lookupRequest(userDb: Db, req: ChatRequest): Promise<Seen> {
  if (!req.requestId) return { kind: "none" };
  const { data: row, error } = await userDb.from("chat_messages").select(REPLY_COLUMNS).eq("request_id", req.requestId).maybeSingle();
  if (error) throw error;
  if (!row) return { kind: "none" };

  let user = row;
  let reply = row.role === "assistant" ? row : null;
  if (row.role === "assistant") {
    const { data } = await userDb.from("chat_messages").select("id,attachments,request_id").eq("id", row.reply_to).maybeSingle();
    user = data ?? { id: row.reply_to, attachments: [], request_id: null };
  } else {
    const { data } = await userDb.from("chat_messages").select(REPLY_COLUMNS).eq("conversation_id", row.conversation_id)
      .eq("role", "assistant").gt("seq", row.seq).is("replaced_by", null).order("seq").limit(1);
    reply = data?.[0] ?? null;
  }
  const { data: conv } = await userDb.from("chat_conversations").select("id,title,busy_until").eq("id", row.conversation_id).maybeSingle();
  const busy = !!conv?.busy_until && new Date(conv.busy_until).getTime() > Date.now();

  const plan = planSeen({
    conversationMatches: !req.conversationId || req.conversationId === row.conversation_id,
    hasReply: !!reply,
    busy,
  });
  const ids = { conversation_id: row.conversation_id, user_message_id: user.id };
  switch (plan) {
    case "conflict":
      return { kind: "respond", response: fail(409, "request_id_conflict", "That request_id was used in another conversation") };
    case "in_progress":
      return { kind: "respond", response: fail(409, "in_progress", "Still answering this request. Read the conversation or retry in a moment.", ids) };
    case "replay": {
      const [{ data: refs }, { data: actions }] = await Promise.all([
        userDb.rpc("chat_live_references", { p_conversation: row.conversation_id, p_refs: reply.references }),
        userDb.rpc("chat_live_actions", { p_actions: reply.actions }),
      ]);
      const events = replayEvents(
        { id: row.conversation_id, title: conv?.title ?? "" },
        { id: user.id, request_id: user.request_id ?? null, attachments: user.attachments },
        { ...reply, tools: reply.tools ?? [], memories: reply.memories ?? [] },
        refs ?? emptyRefs(),
        actions ?? [],
      );
      return { kind: "respond", response: new Response(events.map(([n, d]) => sseText(n, d)).join(""), { headers: SSE_HEADERS }) };
    }
    case "resume":
      if (row.role !== "user") return { kind: "respond", response: fail(409, "in_progress", "Still answering this request.", ids) };
      return { kind: "resume", userRowId: row.id, conversationId: row.conversation_id };
  }
  return { kind: "none" };
}

// Keeps the isolate alive after the client goes away, so a dropped connection doesn't end the reply.
function keepAlive(p: Promise<unknown>) {
  // deno-lint-ignore no-explicit-any
  (globalThis as any).EdgeRuntime?.waitUntil?.(p);
}

Deno.serve(async (req) => {
  const requestStart = Date.now();
  if (req.method === "OPTIONS") return new Response(null, { headers: CORS });
  if (req.method !== "POST") return fail(405, "method_not_allowed", "POST only");

  const auth = req.headers.get("Authorization") ?? "";
  if (!/^Bearer\s+\S+/i.test(auth)) return fail(401, "unauthorized", "Sign in first");
  if (!ANTHROPIC_API_KEY || !SERVICE_ROLE_KEY) return fail(503, "not_configured", "Chat isn't set up on this server yet");

  // ----- input --------------------------------------------------------------
  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return fail(400, "bad_request", "Body must be JSON");
  }
  let input: ChatRequest;
  let appAtts: AppAttachment[] = [];
  try {
    input = parseRequest(body, LIMITS.message);
    if (!input.regenerate) appAtts = parseAttachments(body.attachments);
  } catch (e) {
    return fail(400, (e as RequestError | InputError).code ?? "bad_request", (e as Error).message);
  }
  if (!input.regenerate && !input.message && appAtts.length === 0) return fail(400, "empty_message", "Write something or attach something");

  const userDb = client(auth, false);
  const agentDb = client(auth, true);
  const adminDb = adminClient();

  // ----- a request id seen before (free: no rate limit, no model call) -------
  let seen: Seen;
  try {
    seen = await lookupRequest(userDb, input);
  } catch (e) {
    return serverError("lookup", e);
  }
  if (seen.kind === "respond") return seen.response;
  const resumeOf = seen.kind === "resume" ? seen.userRowId : null;
  const conversationId = seen.kind === "resume" ? seen.conversationId : input.conversationId;

  // ----- limits, conversation -----------------------------------------------
  try {
    const over = await takeLimits(userDb, LIMITS_PER_USER);
    if (over) {
      return fail(429, "rate_limited", over.windowS >= 86_400 ? "That's a lot of chat for one day. Try again tomorrow." : "Too many messages in a minute. Wait a moment.");
    }
  } catch (e) {
    if (e instanceof AuthError) return fail(401, "unauthorized", "Sign in again");
    throw e;
  }

  let conv: Conv | null = null;
  if (conversationId) {
    const { data, error } = await userDb.from("chat_conversations").select("id,title,owner_id").eq("id", conversationId).maybeSingle();
    if (error) return serverError("conversation", error);
    if (!data) return fail(404, "not_found", "No such conversation");
    conv = data;
  }

  // ----- attachments (new messages only) -------------------------------------
  const resolved: ResolvedAttachment[] = [];
  const attachmentCandidates = emptyIds();
  try {
    for (const a of appAtts) {
      if (a.type === "memory") {
        const { data } = await userDb.from("claims")
          .select("id,entity_id,text,sensitivity,status,entity:entities!claims_entity_id_fkey(name)")
          .eq("id", a.id).in("status", LIVE).maybeSingle();
        if (!data) throw new InputError("attachment_not_found", "That memory isn't there anymore");
        resolved.push(resolveMemory(data));
        mergeIds(attachmentCandidates, { claims: [data.id], entities: [data.entity_id] });
      } else if (a.type === "topic") {
        const { data, error } = await agentDb.rpc("get_entity", { p_ref: a.id, p_depth: "brief" });
        if (error || !data?.found) throw new InputError("attachment_not_found", "That topic is gone, so it can't be attached");
        const shown = candidatesFrom("get_entity", {}, data);
        const sens = await shownFloor(agentDb, { claims: shown.claims, entities: shown.entities.length ? shown.entities : [a.id] });
        resolved.push(resolveTopic(a.id, data, sens));
        mergeIds(attachmentCandidates, shown);
      } else if (a.type === "source") {
        const { data } = await userDb.from("sources").select("id,title,body,kind,sensitivity").eq("id", a.id).maybeSingle();
        if (!data) throw new InputError("attachment_not_found", "That source isn't there anymore");
        resolved.push(resolveSource(data));
      } else {
        resolved.push(resolveAppSupplied(a as Exclude<AppAttachment, { id: string }>));
      }
    }
  } catch (e) {
    if (e instanceof InputError) return fail(422, e.code, e.message);
    throw e;
  }

  if (!conv) {
    // A new conversation takes the request id as its id, so a duplicate first send can't make two.
    const id = input.requestId ?? crypto.randomUUID();
    const { data, error } = await userDb.from("chat_conversations").insert({ id, title: titleFrom(input.message, resolved) })
      .select("id,title,owner_id").single();
    if (error?.code === "23505") {
      const { data: mine } = await userDb.from("chat_conversations").select("id,title,owner_id").eq("id", id).maybeSingle();
      if (!mine) return fail(409, "request_id_conflict", "That request_id can't be used. Send a new one.");
      conv = mine;
    } else if (error) {
      return serverError("create conversation", error);
    } else {
      conv = data;
    }
  }
  const c = conv!;

  // ----- turn lock -----------------------------------------------------------
  const { data: claimed, error: claimErr } = await userDb.rpc("chat_claim_turn", { p_conversation: c.id, p_seconds: TURN_LOCK_S });
  if (claimErr) return serverError("claim", claimErr);
  if (!claimed) {
    if (input.requestId) {
      const again = await lookupRequest(userDb, input).catch(() => ({ kind: "none" }) as Seen);
      if (again.kind === "respond") return again.response;
    }
    return fail(409, "busy", "Still answering the last message in this conversation");
  }
  const release = () => userDb.rpc("chat_release_turn", { p_conversation: c.id }).then(() => {}, () => {});
  await userDb.from("chat_conversations").update({ stop_requested_at: null }).eq("id", c.id); // a Stop from before this turn
  const bail = async (res: Response) => {
    await release();
    return res;
  };

  // ----- transcript (service role: clients can't read api_json) ---------------
  const { data: allRows, error: histErr } = await adminDb.from("chat_messages")
    .select("id,seq,role,text,api_json,retrieved,wrote,memories,attachments,replaced_by")
    .eq("conversation_id", c.id).eq("owner_id", c.owner_id).order("seq").limit(MAX_HISTORY_ROWS * 2);
  if (histErr) return bail(serverError("history", histErr));
  const rows = (allRows as TranscriptRow[]).filter((r) => !r.replaced_by);
  const latestUser = rows.filter((r) => r.role === "user").at(-1) ?? null;

  // What this turn answers: a new message, a stored message whose reply never landed (resume), or
  // the latest message again (regenerate).
  let userMessageId: string;
  let message: string;
  let content: unknown;
  let shownAtts: Json[];
  let historyRows: TranscriptRow[];
  let alreadyWrote: Json[] = [];
  let replaces: string | null = null;
  const targetId = input.regenerate ?? resumeOf;

  if (targetId) {
    const target = rows.find((r) => r.id === targetId && r.role === "user");
    if (!target) return bail(fail(404, "not_found", "No such message in this conversation"));
    if (!canRegenerate(target.seq, latestUser?.seq ?? null)) {
      return bail(fail(409, "not_latest", "Only the latest message can be answered again"));
    }
    const oldReply = rows.filter((r) => r.role === "assistant" && r.seq > target.seq).at(-1) ?? null;
    if (input.regenerate) replaces = oldReply?.id ?? null;
    else if (oldReply) return bail(fail(409, "in_progress", "This request was already answered. Retry to get it.")); // raced a replay
    userMessageId = target.id;
    message = target.text;
    content = JSON.parse(target.api_json);
    shownAtts = target.attachments ?? [];
    historyRows = rows.filter((r) => r.seq < target.seq);
    // Legacy rows have no `wrote`; their reply's memories say the same thing.
    alreadyWrote = (target.wrote?.length ? target.wrote : oldReply?.memories) ?? [];
    mergeIds(attachmentCandidates, target.retrieved ?? emptyIds());
  } else {
    if (rows.length >= MAX_HISTORY_ROWS) return bail(fail(409, "conversation_full", "This conversation is full. Start a new one."));
    userMessageId = crypto.randomUUID();
    message = input.message;
    const attIds = resolved.map(() => crypto.randomUUID());
    const today = new Date().toISOString().slice(0, 10);
    content = userContent(message, resolved.map((a, i) => attachmentBlock(attIds[i], a)), today);
    shownAtts = resolved.map((a, i) => ({ id: attIds[i], type: a.type, title: a.title, ref_id: a.ref_id, private: a.sensitivity !== "normal" }));
    historyRows = rows;

    const { error } = await adminDb.from("chat_messages").insert({
      id: userMessageId, conversation_id: c.id, owner_id: c.owner_id, role: "user", text: message,
      api_json: JSON.stringify(content), attachments: shownAtts, request_id: input.requestId, retrieved: attachmentCandidates,
    });
    if (error?.code === "23505" && input.requestId) {
      await release();
      const again = await lookupRequest(userDb, input).catch(() => ({ kind: "none" }) as Seen);
      return again.kind === "respond" ? again.response : fail(409, "in_progress", "Still answering this request.");
    }
    if (error) return bail(serverError("save message", error));
    if (resolved.length) {
      const { error: e2 } = await adminDb.from("chat_attachments").insert(resolved.map((a, i) => ({
        id: attIds[i], owner_id: c.owner_id, conversation_id: c.id, message_id: userMessageId, type: a.type, ref_id: a.ref_id,
        title: a.title, url: a.url, provider: a.provider, summary: a.summary, body: a.body, sensitivity: a.sensitivity,
      })));
      if (e2) return bail(serverError("save attachments", e2));
    }
  }

  // Retrieval candidates: everything earlier turns looked up or attached, plus this message's
  // attachments. Tool results this turn add to it. Citations must come from this set.
  const candidates = emptyIds();
  for (const r of historyRows) mergeIds(candidates, r.retrieved ?? emptyIds());
  mergeIds(candidates, attachmentCandidates);

  // What save_memories may quote: this message; the previous reply plus this message, when the
  // user said yes to something the assistant proposed; or any attachment still in this conversation.
  const previousReply = historyRows.filter((r) => r.role === "assistant" && r.text.trim()).at(-1)?.text ?? "";
  const sourceFor = async (from: string): Promise<SourceText | null> => {
    if (from === "message") return message ? { body: message, title: null, kind: "chat", floor: "normal" } : null;
    if (from === "confirmation") {
      if (!message || !previousReply) return null;
      // The reply may have drawn on a Private attachment or on anything a lookup showed: a memory,
      // a topic, or the status and goal facts printed into a topic's summary line, which come back
      // with no claim id. The strictest of those sets the floor.
      const { data: atts, error: attsError } = await adminDb.from("chat_attachments").select("sensitivity")
        .eq("conversation_id", c.id).eq("owner_id", c.owner_id).is("revoked_at", null);
      if (attsError) throw attsError;
      const read = await shownFloor(agentDb, candidates);
      const floor = stricter(strictestOf((atts ?? []).map((a: { sensitivity: string }) => a.sensitivity)), read);
      return { body: confirmationBody(previousReply, message), title: "Confirmed in chat", kind: "chat", floor };
    }
    if (!isUuid(from)) return null;
    const { data } = await adminDb.from("chat_attachments").select("type,title,body,sensitivity")
      .eq("id", from).eq("conversation_id", c.id).eq("owner_id", c.owner_id).is("revoked_at", null).maybeSingle();
    if (!data) return null;
    const kind = ({ link: "url", file: "file", photo: "file", connector: "import" } as Record<string, string>)[data.type] ?? "chat";
    return { body: data.body, title: data.title, kind, floor: data.sensitivity as Sensitivity };
  };

  let tools;
  try {
    tools = chatTools(await predicates(agentDb));
  } catch (e) {
    return bail(serverError("predicates", e));
  }

  const history = historyMessages(historyRows);
  const anthropic = new Anthropic({ apiKey: ANTHROPIC_API_KEY });
  // Only an explicit Stop (chat_stop) or the deadline ends a reply. A dropped connection just stops
  // the events; the reply still finishes and is stored, and the app gets it back by request id.
  const abort = new AbortController();
  let stopReason: "stop" | "deadline" | null = null;

  // ----- the turn, streamed --------------------------------------------------
  let controller: ReadableStreamDefaultController<Uint8Array> | null = null;
  let open = true;
  const enc = new TextEncoder();
  const send = (name: string, data: unknown) => {
    if (!open || !controller) return;
    try {
      controller.enqueue(enc.encode(sseText(name, data)));
    } catch {
      open = false;
    }
  };
  const stream = new ReadableStream<Uint8Array>({
    start(c) {
      controller = c;
    },
    cancel() {
      open = false; // the client left; the turn carries on
    },
  });

  const turnDone = (async () => {
    {
      const poll = setInterval(() => {
        userDb.from("chat_conversations").select("stop_requested_at").eq("id", c.id).maybeSingle()
          .then(({ data }: { data: { stop_requested_at: string | null } | null }) => {
            if (data?.stop_requested_at && !abort.signal.aborted) {
              stopReason = "stop";
              abort.abort();
            }
          }, () => {});
      }, STOP_POLL_MS);
      const deadline = setTimeout(() => {
        stopReason = "deadline";
        abort.abort();
      }, Math.max(TURN_DEADLINE_MS - (Date.now() - requestStart), 1_000));

      const turn: MessageParam[] = [];
      const toolLog: { id: string; name: string; label: string; ok: boolean }[] = [];
      const memories: Json[] = [];
      const wrote: Json[] = [...alreadyWrote];
      const retrieved = emptyIds(); // this turn's tool results
      const refs: References = emptyRefs();
      const names = new Map<string, string>();
      const openTopics: string[] = [];
      const usage: Usage = { input_tokens: 0, output_tokens: 0, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 };
      let status: "complete" | "stopped" | "error" = "complete";
      let errorOut: { code: string; message: string } | null = null;
      let servedBy = MODEL;

      // The model names what it used; only ids it was shown, and that the chat agent may still read
      // (or the exact memory the user attached), become references.
      const cite = async (raw: Record<string, unknown>): Promise<string> => {
        const want = requestedCitations(raw, candidates);
        const found = new Map<string, { id: string; entity_id: string }>();
        if (want.claims.length) {
          const { data: shared } = await agentDb.from("claims").select("id,entity_id").in("id", want.claims).in("status", LIVE);
          for (const x of shared ?? []) found.set(x.id, x);
          const rest = want.claims.filter((id) => !found.has(id));
          if (rest.length) {
            const { data: att } = await userDb.from("chat_attachments").select("ref_id")
              .eq("conversation_id", c.id).eq("type", "memory").in("ref_id", rest);
            const attached = (att ?? []).map((a: { ref_id: string }) => a.ref_id);
            if (attached.length) {
              const { data: mine } = await userDb.from("claims").select("id,entity_id").in("id", attached).in("status", LIVE);
              for (const x of mine ?? []) found.set(x.id, x);
            }
          }
        }
        const claims = want.claims.filter((id) => found.has(id)).map((id) => found.get(id)!);
        const entityIds = [...new Set([...want.entities, ...claims.map((x) => x.entity_id)])];
        const visible = new Set<string>();
        if (entityIds.length) {
          const { data: ents } = await agentDb.from("entities").select("id,name").in("id", entityIds).is("merged_into", null);
          for (const e of ents ?? []) {
            visible.add(e.id);
            names.set(e.id, e.name);
          }
        }
        addCitations(refs, claims, want.entities, visible);
        for (const t of Array.isArray(raw.open_topics) ? raw.open_topics : []) {
          if (isUuid(t) && !openTopics.includes(t.toLowerCase())) openTopics.push(t.toLowerCase());
        }
        send("references", refs);
        const dropped = want.rejected + (want.claims.length - claims.length) + (want.entities.length - want.entities.filter((e) => visible.has(e)).length);
        return `Cited ${claims.length} ${claims.length === 1 ? "memory" : "memories"}.` +
          (dropped > 0 ? ` ${dropped} id${dropped === 1 ? " was" : "s were"} not from your lookups or not readable, and ${dropped === 1 ? "was" : "were"} left out.` : "");
      };

      send("start", {
        conversation_id: c.id, title: c.title, user_message_id: userMessageId, attachments: shownAtts,
        request_id: input.requestId, ...(replaces ? { replaces } : {}),
      });

      try {
        for (let step = 0; step < MAX_STEPS; step++) {
          if (abort.signal.aborted) throw new Error("stopped");
          let partial = "";
          const s = anthropic.beta.messages.stream({
            model: MODEL,
            max_tokens: 16_000,
            system: SYSTEM_PROMPT,
            tools,
            messages: [...history, { role: "user", content: content as Anthropic.Beta.BetaContentBlockParam[] }, ...turn],
            thinking: { type: "adaptive", block_binding: { prefix_mismatch_behavior: "drop_block" } },
            output_config: { effort: EFFORT },
            cache_control: { type: "ephemeral" },
            ...(FALLBACKS ? { fallbacks: "default" as const } : {}),
            betas: ["thinking-binding-controls-2026-08-01", ...(FALLBACKS ? ["server-side-fallback-2026-07-01"] : [])],
          }, { signal: abort.signal });
          s.on("text", (delta) => {
            partial += delta;
            send("text", { delta });
          });

          let msg: Anthropic.Beta.BetaMessage;
          try {
            msg = await s.finalMessage();
          } catch (e) {
            if (partial.trim()) turn.push({ role: "assistant", content: [{ type: "text", text: partial }] });
            throw e;
          }
          servedBy = msg.model;
          usage.input_tokens += msg.usage.input_tokens ?? 0;
          usage.output_tokens += msg.usage.output_tokens ?? 0;
          usage.cache_read_input_tokens += msg.usage.cache_read_input_tokens ?? 0;
          usage.cache_creation_input_tokens += msg.usage.cache_creation_input_tokens ?? 0;

          const echoed = echoContent(msg.content);
          if (echoed.length) turn.push({ role: "assistant", content: echoed as Anthropic.Beta.BetaContentBlockParam[] });

          if (msg.stop_reason === "refusal") {
            status = "error";
            errorOut = { code: "refused", message: ERROR_MESSAGES.refused };
            break;
          }
          const calls = echoed.filter((b) => b.type === "tool_use") as Anthropic.Beta.BetaToolUseBlock[];
          if (msg.stop_reason === "pause_turn") continue;
          if (msg.stop_reason !== "tool_use" || !calls.length) break;
          if (step === MAX_STEPS - 1) break; // sealTurn answers the dangling calls

          const results: ToolResult[] = [];
          for (const call of calls) {
            const args = (call.input ?? {}) as Record<string, unknown>;
            const label = toolLabel(call.name, args);
            const quiet = call.name === "cite"; // bookkeeping, not something to show
            if (!quiet) send("tool", { id: call.id, name: call.name, label, state: "running" });
            const out = await runTool({
              agentDb, adminDb, source: sourceFor, cite,
              savesBlocked: savesBlockedNote(alreadyWrote.length), // earlier attempts only
            }, call.name, args);
            if (!quiet) {
              toolLog.push({ id: call.id, name: call.name, label, ok: !out.isError });
              send("tool", { id: call.id, name: call.name, label, state: out.isError ? "error" : "done" });
            }
            if (out.candidates) {
              mergeIds(retrieved, out.candidates);
              mergeIds(candidates, out.candidates);
            }
            if (out.memories) {
              const ev = memoriesEvent(out.memories);
              memories.push(ev);
              wrote.push(ev);
              send("memories", ev);
              // recorded on the message right away, so a retry or regenerate can't save it twice
              await adminDb.from("chat_messages").update({ wrote }).eq("id", userMessageId);
            }
            results.push({ type: "tool_result", tool_use_id: call.id, content: out.content, is_error: out.isError || undefined });
          }
          turn.push({ role: "user", content: results });
        }
      } catch (e) {
        if (abort.signal.aborted) {
          status = "stopped";
          if (stopReason === "deadline") errorOut = { code: "timeout", message: ERROR_MESSAGES.timeout };
        } else if (e instanceof AuthError) {
          status = "error";
          errorOut = { code: "unauthorized", message: ERROR_MESSAGES.unauthorized };
        } else if (e instanceof Anthropic.RateLimitError) {
          status = "error";
          errorOut = { code: "model_busy", message: ERROR_MESSAGES.model_busy };
        } else if (e instanceof Anthropic.APIError) {
          status = "error";
          errorOut = { code: "model_error", message: ERROR_MESSAGES.model_error };
          console.error("anthropic", e.status, e.message);
        } else {
          status = "error";
          errorOut = { code: "server_error", message: ERROR_MESSAGES.server_error };
          console.error(e);
        }
      }

      clearInterval(poll);
      clearTimeout(deadline);
      const actions: Action[] = buildActions(openTopics, refs, names, pendingCount(memories as ReturnType<typeof memoriesEvent>[]));
      sealTurn(turn);
      // Always stored, even empty: a retry with the same request id then replays it instead of
      // answering again.
      let assistantId: string | null = crypto.randomUUID();
      {
        // A regenerate that didn't finish keeps the earlier reply on screen: the failed attempt is
        // stored (so its request id replays) but hidden behind the reply it tried to replace.
        const keepOld = !!replaces && status !== "complete";
        const { error } = await adminDb.from("chat_messages").insert({
          id: assistantId, conversation_id: c.id, owner_id: c.owner_id, role: "assistant", text: answerText(turn),
          api_json: JSON.stringify(turn), tools: toolLog, memories, status, model: servedBy, usage,
          reply_to: userMessageId, request_id: input.regenerate ? input.requestId : null,
          references: refs, retrieved, actions, error_code: errorOut?.code ?? null,
          replaced_by: keepOld ? replaces : null,
        });
        if (error) {
          console.error("save assistant", error.message);
          assistantId = null;
        } else if (replaces && !keepOld) {
          await adminDb.from("chat_messages").update({ replaced_by: assistantId }).eq("id", replaces);
        }
      }
      await release();

      send("references", refs);
      send("actions", { actions });
      if (errorOut) send("error", errorOut);
      send("done", { assistant_message_id: assistantId, status, usage });
      if (open) {
        try {
          (controller as ReadableStreamDefaultController<Uint8Array> | null)?.close();
        } catch { /* client already gone */ }
      }
    }
  })();
  keepAlive(turnDone);

  return new Response(stream, { headers: SSE_HEADERS });
});
