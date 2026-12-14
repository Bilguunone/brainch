// Brainch chat: POST /functions/v1/chat streams one turn of a conversation with an agent that
// answers from the user's memories and proposes new ones. Server-sent events; contract in
// docs/chat-api.md.
//
// Two database sessions, both the user's own token:
//   userDb  - plain session: conversations, messages, attachments, @-mentioned memories.
//   agentDb - same token plus `x-brainch-agent: chat`, which the SQL treats as an agent: Shared
//             memories only, writes go to the Inbox unless Auto-add is on. Every memory tool
//             call goes through this one.

import Anthropic from "npm:@anthropic-ai/sdk@1.20.0";
import { createClient } from "npm:@supabase/supabase-js@2";
import { AuthError, isAuthError, type Json, predicates, takeLimits } from "../_shared/memory.ts";
import {
  type AppAttachment, attachmentBlock, InputError, LIMITS, parseAttachments, type ResolvedAttachment, resolveAppSupplied,
  resolveMemory, resolveSource, resolveTopic, type Sensitivity,
} from "./attachments.ts";
import {
  answerText, chatTools, echoContent, historyMessages, sealTurn, SYSTEM_PROMPT, toolLabel, userContent,
} from "./prompt.ts";
import { runTool, type SourceText } from "./tools.ts";

type MessageParam = Anthropic.Beta.BetaMessageParam;
type ToolResult = Anthropic.Beta.BetaToolResultBlockParam;

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SUPABASE_ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY")!;
const ANTHROPIC_API_KEY = Deno.env.get("ANTHROPIC_API_KEY");
const MODEL = Deno.env.get("BRAINCH_CHAT_MODEL") ?? "claude-opus-5-5";
const EFFORT = (Deno.env.get("BRAINCH_CHAT_EFFORT") ?? "low") as "low" | "medium" | "high";

const MAX_STEPS = 8; // model calls per turn (each tool round is one)
const MAX_HISTORY_ROWS = 400; // then the app starts a new conversation
const TURN_LOCK_S = 180;
const LIMITS_PER_USER: [string, number, number][] = [["chat", 10, 60], ["chat:day", 300, 86_400]];
// Server-side refusal fallback ("default" routes by refusal category). Only some models take it.
const FALLBACKS = /^claude-(opus-5|fable-5|sonnet-5-5)/.test(MODEL);

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });
}
function fail(status: number, code: string, message: string) {
  return json({ error: { code, message } }, status);
}

function sse(name: string, data: unknown) {
  return new TextEncoder().encode(`event: ${name}\ndata: ${JSON.stringify(data)}\n\n`);
}

function client(auth: string, agent: boolean) {
  return createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    global: { headers: { Authorization: auth, ...(agent ? { "x-brainch-agent": "chat" } : {}) } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
}

function titleFrom(message: string, atts: ResolvedAttachment[]) {
  const t = message.replace(/\s+/g, " ").trim() || atts.find((a) => a.title)?.title || "New chat";
  return t.length > 60 ? t.slice(0, 59).trimEnd() + "…" : t;
}

type Usage = { input_tokens: number; output_tokens: number; cache_read_input_tokens: number; cache_creation_input_tokens: number };

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: CORS });
  if (req.method !== "POST") return fail(405, "method_not_allowed", "POST only");

  const auth = req.headers.get("Authorization") ?? "";
  if (!/^Bearer\s+\S+/i.test(auth)) return fail(401, "unauthorized", "Sign in first");
  if (!ANTHROPIC_API_KEY) return fail(503, "not_configured", "Chat isn't set up on this server yet");

  // ----- input --------------------------------------------------------------
  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return fail(400, "bad_request", "Body must be JSON");
  }
  const message = typeof body.message === "string" ? body.message.trim() : "";
  if (message.length > LIMITS.message) return fail(400, "message_too_long", `Messages can be up to ${LIMITS.message} characters`);
  let appAtts;
  try {
    appAtts = parseAttachments(body.attachments);
  } catch (e) {
    return fail(400, (e as InputError).code ?? "bad_attachment", (e as Error).message);
  }
  if (!message && appAtts.length === 0) return fail(400, "empty_message", "Write something or attach something");
  const conversationId = body.conversation_id ?? null;
  if (conversationId !== null && (typeof conversationId !== "string" || !/^[0-9a-f-]{36}$/i.test(conversationId))) {
    return fail(400, "bad_request", "conversation_id must be a uuid");
  }

  const userDb = client(auth, false);
  const agentDb = client(auth, true);

  // ----- limits, conversation, turn lock -------------------------------------
  try {
    const over = await takeLimits(userDb, LIMITS_PER_USER);
    if (over) {
      return fail(429, "rate_limited", over.windowS >= 86_400 ? "That's a lot of chat for one day. Try again tomorrow." : "Too many messages in a minute. Wait a moment.");
    }
  } catch (e) {
    if (e instanceof AuthError) return fail(401, "unauthorized", "Sign in again");
    throw e;
  }

  let conv: { id: string; title: string };
  if (conversationId) {
    const { data, error } = await userDb.from("chat_conversations").select("id,title").eq("id", conversationId).maybeSingle();
    if (error) return isAuthError(error) ? fail(401, "unauthorized", "Sign in again") : fail(500, "server_error", error.message);
    if (!data) return fail(404, "not_found", "No such conversation");
    conv = data;
  } else {
    conv = { id: crypto.randomUUID(), title: "" }; // created below, once attachments resolve
  }

  // ----- attachments ---------------------------------------------------------
  const resolved: ResolvedAttachment[] = [];
  try {
    for (const a of appAtts) {
      if (a.type === "memory") {
        const { data } = await userDb.from("claims")
          .select("id,text,sensitivity,status,entity:entities!claims_entity_id_fkey(name)")
          .eq("id", a.id).in("status", ["active", "pending"]).maybeSingle();
        if (!data) throw new InputError("attachment_not_found", "That memory isn't there anymore");
        resolved.push(resolveMemory(data));
      } else if (a.type === "topic") {
        const { data, error } = await agentDb.rpc("get_entity", { p_ref: a.id, p_depth: "brief" });
        if (error || !data) throw new InputError("attachment_not_found", "That topic is Private or gone, so it can't be attached");
        resolved.push(resolveTopic(a.id, data));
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

  if (!conversationId) {
    conv.title = titleFrom(message, resolved);
    const { error } = await userDb.from("chat_conversations").insert({ id: conv.id, title: conv.title });
    if (error) return isAuthError(error) ? fail(401, "unauthorized", "Sign in again") : fail(500, "server_error", error.message);
  }

  const { data: claimed, error: claimErr } = await userDb.rpc("chat_claim_turn", { p_conversation: conv.id, p_seconds: TURN_LOCK_S });
  if (claimErr) return fail(500, "server_error", claimErr.message);
  if (!claimed) return fail(409, "busy", "Still answering the last message in this conversation");
  const release = () => userDb.rpc("chat_release_turn", { p_conversation: conv.id }).then(() => {}, () => {});

  // ----- history + this user turn --------------------------------------------
  const { data: rows, error: histErr } = await userDb.from("chat_messages").select("role,api_json")
    .eq("conversation_id", conv.id).order("seq").limit(MAX_HISTORY_ROWS + 1);
  if (histErr) {
    await release();
    return fail(500, "server_error", histErr.message);
  }
  if (rows.length >= MAX_HISTORY_ROWS) {
    await release();
    return fail(409, "conversation_full", "This conversation is full. Start a new one.");
  }

  const userMessageId = crypto.randomUUID();
  const attIds: string[] = resolved.map(() => crypto.randomUUID());
  const today = new Date().toISOString().slice(0, 10);
  const content = userContent(message, resolved.map((a, i) => attachmentBlock(attIds[i], a)), today);
  const shownAtts = resolved.map((a, i) => ({ id: attIds[i], type: a.type, title: a.title, ref_id: a.ref_id, private: a.sensitivity !== "normal" }));

  {
    const { error } = await userDb.from("chat_messages").insert({
      id: userMessageId, conversation_id: conv.id, role: "user", text: message,
      api_json: JSON.stringify(content), attachments: shownAtts,
    });
    if (!error && resolved.length) {
      const { error: e2 } = await userDb.from("chat_attachments").insert(resolved.map((a, i) => ({
        id: attIds[i], conversation_id: conv.id, message_id: userMessageId, type: a.type, ref_id: a.ref_id,
        title: a.title, url: a.url, provider: a.provider, summary: a.summary, body: a.body, sensitivity: a.sensitivity,
      })));
      if (e2) {
        await release();
        return fail(500, "server_error", e2.message);
      }
    }
    if (error) {
      await release();
      return fail(500, "server_error", error.message);
    }
  }

  // What save_memories may quote: the latest message, or any attachment in this conversation.
  const sourceFor = async (from: string): Promise<SourceText | null> => {
    if (from === "message") return message ? { body: message, title: null, kind: "chat", floor: "normal" } : null;
    const i = attIds.indexOf(from);
    if (i >= 0) return { body: resolved[i].body, title: resolved[i].title, kind: resolved[i].source_kind, floor: resolved[i].sensitivity };
    if (!/^[0-9a-f-]{36}$/i.test(from)) return null;
    const { data } = await userDb.from("chat_attachments").select("type,title,body,sensitivity")
      .eq("id", from).eq("conversation_id", conv.id).maybeSingle();
    if (!data) return null;
    const kind = ({ link: "url", file: "file", photo: "file", connector: "import" } as Record<string, string>)[data.type] ?? "chat";
    return { body: data.body, title: data.title, kind, floor: data.sensitivity as Sensitivity };
  };

  let tools;
  try {
    tools = chatTools(await predicates(agentDb));
  } catch (e) {
    await release();
    return isAuthError(e as Json) ? fail(401, "unauthorized", "Sign in again") : fail(500, "server_error", (e as Error).message);
  }

  const history = historyMessages(rows);
  const anthropic = new Anthropic({ apiKey: ANTHROPIC_API_KEY });
  const abort = new AbortController();
  req.signal.addEventListener("abort", () => abort.abort());

  // ----- the turn, streamed --------------------------------------------------
  const stream = new ReadableStream<Uint8Array>({
    async start(controller) {
      let open = true;
      const send = (name: string, data: unknown) => {
        if (!open) return;
        try {
          controller.enqueue(sse(name, data));
        } catch {
          open = false;
        }
      };

      const turn: MessageParam[] = [];
      const toolLog: { name: string; label: string; ok: boolean }[] = [];
      const memories: Json[] = [];
      const usage: Usage = { input_tokens: 0, output_tokens: 0, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 };
      let status: "complete" | "stopped" | "error" = "complete";
      let errorOut: { code: string; message: string } | null = null;
      let servedBy = MODEL;

      send("start", { conversation_id: conv.id, title: conv.title, user_message_id: userMessageId, attachments: shownAtts });

      try {
        for (let step = 0; step < MAX_STEPS; step++) {
          let partial = "";
          const s = anthropic.beta.messages.stream({
            model: MODEL,
            max_tokens: 16_000,
            system: SYSTEM_PROMPT,
            tools,
            messages: [...history, { role: "user", content }, ...turn],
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
            errorOut = { code: "refused", message: "Claude declined to answer that." };
            break;
          }
          const calls = echoed.filter((b) => b.type === "tool_use") as Anthropic.Beta.BetaToolUseBlock[];
          if (msg.stop_reason === "pause_turn") continue;
          if (msg.stop_reason !== "tool_use" || !calls.length) break;
          if (step === MAX_STEPS - 1) break; // sealTurn answers the dangling calls

          const results: ToolResult[] = [];
          for (const call of calls) {
            const input = (call.input ?? {}) as Record<string, unknown>;
            const label = toolLabel(call.name, input);
            send("tool", { id: call.id, name: call.name, label, state: "running" });
            const out = await runTool({ agentDb, source: sourceFor }, call.name, input);
            toolLog.push({ name: call.name, label, ok: !out.isError });
            send("tool", { id: call.id, name: call.name, label, state: out.isError ? "error" : "done" });
            if (out.memories) {
              memories.push(out.memories);
              send("memories", out.memories);
            }
            results.push({ type: "tool_result", tool_use_id: call.id, content: out.content, is_error: out.isError || undefined });
          }
          turn.push({ role: "user", content: results });
        }
      } catch (e) {
        if (abort.signal.aborted) {
          status = "stopped";
        } else if (e instanceof AuthError) {
          status = "error";
          errorOut = { code: "unauthorized", message: "Sign in again" };
        } else if (e instanceof Anthropic.RateLimitError) {
          status = "error";
          errorOut = { code: "model_busy", message: "Claude is busy right now. Try again in a minute." };
        } else if (e instanceof Anthropic.APIError) {
          status = "error";
          errorOut = { code: "model_error", message: "Claude couldn't answer. Try again." };
          console.error("anthropic", e.status, e.message);
        } else {
          status = "error";
          errorOut = { code: "server_error", message: "Something went wrong. Try again." };
          console.error(e);
        }
      }

      sealTurn(turn);
      let assistantId: string | null = null;
      if (turn.length) {
        assistantId = crypto.randomUUID();
        const { error } = await userDb.from("chat_messages").insert({
          id: assistantId, conversation_id: conv.id, role: "assistant", text: answerText(turn),
          api_json: JSON.stringify(turn), tools: toolLog, memories, status, model: servedBy, usage,
        });
        if (error) {
          console.error("save assistant", error.message);
          assistantId = null;
        }
      }
      await release();

      if (errorOut) send("error", errorOut);
      send("done", { assistant_message_id: assistantId, status, usage });
      if (open) {
        try {
          controller.close();
        } catch { /* client already gone */ }
      }
    },
    cancel() {
      abort.abort();
    },
  });

  return new Response(stream, {
    headers: { ...CORS, "Content-Type": "text/event-stream", "Cache-Control": "no-cache", "X-Accel-Buffering": "no" },
  });
});
