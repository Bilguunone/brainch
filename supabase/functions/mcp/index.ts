// Brainch MCP server: one Supabase edge function, stateless streamable HTTP (JSON responses).
// 5 tools: search, get_entity, propose, history, open_questions. Every tool call is ONE database rpc.
//
// Auth: Supabase Auth's OAuth 2.1 server issues the tokens. This function only forwards the
// bearer token to PostgREST, so RLS + the SQL functions decide everything (including the
// agent ceiling and "agents go to the Inbox" unless the user turned on Auto-add).

import { createClient } from "npm:@supabase/supabase-js@2";
import {
  AuthError, backfillEmbeddings, canEmbed, claimHistory, describePredicates, embed, getEntity, isAuthError,
  type Json, logRead, type ReadKind, openQuestions, predicates, readIds, proposeMemories, searchMemories, takeLimits,
} from "../_shared/memory.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SUPABASE_ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
// Public URL of this function exactly as users paste it into Claude / ChatGPT.
const MCP_URL = Deno.env.get("BRAINCH_MCP_URL") ?? `${SUPABASE_URL}/functions/v1/mcp`;
const RESOURCE_METADATA_URL = `${MCP_URL}/.well-known/oauth-protected-resource`;

const SUPPORTED_PROTOCOLS = ["2025-11-25", "2025-06-18", "2025-03-26"];
const SERVER_INFO = { name: "brainch", version: "0.2.0" };

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, mcp-protocol-version, mcp-session-id",
  "Access-Control-Allow-Methods": "POST, GET, OPTIONS",
  "Access-Control-Expose-Headers": "WWW-Authenticate",
};

const INSTRUCTIONS = `Brainch is the user's personal memory: atomic, source-backed claims about entities (people, projects, places, things, the user).
Read before you advise: use search for questions, get_entity for one person/project (depth line|brief|full).
Write with propose. Rules the server enforces:
- Put the raw words the memory comes from in source.body, and classify it (source.sensitivity, source.confidence).
- Every op needs a quote copied VERBATIM from source.body, and text that shares real words with that quote.
- Never claim more confidence than the source, or less sensitivity.
- Use only the listed predicates; use "note" when nothing fits. Don't invent predicates.
- A single-valued fact (e.g. lives_in) that already exists must be changed with op "supersede" + target_id.
- What you propose usually waits in the user's Inbox until they keep it. If they turned on Auto-add, it lands right away;
  each result's status says which (active = saved, pending = in the Inbox). Say so briefly; don't overclaim.
Don't save throwaway chatter, opt-outs ("don't save this", "off the record"), hypotheticals, or raw secrets.
If a save fails as off_limits, the user has ruled that topic out: don't retry or rephrase it, just say it wasn't saved.`;

function tools(predicates: string[]) {
  return [
    {
      name: "search",
      title: "Search memories",
      description: "Hybrid keyword + semantic search over the user's current memories. Returns claims with their entity, confidence and source quote.",
      inputSchema: {
        type: "object",
        properties: {
          query: { type: "string", description: "What to look for, in natural language." },
          project: { type: "string", description: "Optional project entity id to scope the search to." },
          limit: { type: "integer", minimum: 1, maximum: 50, default: 10 },
        },
        required: ["query"],
      },
      annotations: { readOnlyHint: true, openWorldHint: false },
    },
    {
      name: "get_entity",
      title: "Get a person, project or thing",
      description: "Look up one entity by name or id ('me' for the user). depth=line is one sentence, brief adds the summary or recent facts, full returns every current fact and inbound link. For projects, brief is the project context.",
      inputSchema: {
        type: "object",
        properties: {
          ref: { type: "string", description: "Entity name, alias, id, or 'me'." },
          depth: { type: "string", enum: ["line", "brief", "full"], default: "brief" },
        },
        required: ["ref"],
      },
      annotations: { readOnlyHint: true, openWorldHint: false },
    },
    {
      name: "propose",
      title: "Propose memory changes",
      description: "Propose new or corrected memories. All ops are validated together (all-or-nothing) and land in the user's Inbox as one card, or are saved right away if the user turned on Auto-add (see each claim's status).",
      inputSchema: {
        type: "object",
        properties: {
          source: {
            type: "object",
            properties: {
              body: { type: "string", description: "The raw words this comes from, e.g. the user's message." },
              title: { type: "string" },
              kind: { type: "string", enum: ["chat", "file", "url", "voice", "import"], default: "chat" },
              confidence: { type: "string", enum: ["uncertain", "inferred", "confirmed"] },
              sensitivity: { type: "string", enum: ["normal", "private", "financial", "health", "intimate"] },
            },
            required: ["body", "confidence", "sensitivity"],
          },
          ops: {
            type: "array",
            minItems: 1,
            maxItems: 50,
            items: {
              type: "object",
              properties: {
                op: { type: "string", enum: ["assert", "supersede", "retract"], default: "assert" },
                target_id: { type: "string", description: "Claim id to supersede or retract." },
                entity: {
                  description: "'me', an existing name, {id}, or {name, kind} to create one.",
                  oneOf: [
                    { type: "string" },
                    {
                      type: "object",
                      properties: {
                        id: { type: "string" },
                        name: { type: "string" },
                        kind: { type: "string", enum: ["person", "project", "place", "org", "thing", "concept"] },
                      },
                    },
                  ],
                },
                predicate: { type: "string", enum: predicates },
                value: { description: "Type depends on the predicate: entity ref, text, YYYY-MM-DD, number or {num, unit}, or an enum value." },
                text: { type: "string", description: "One atomic, readable statement." },
                quote: { type: "string", description: "Exact span copied from source.body." },
                confidence: { type: "string", enum: ["uncertain", "inferred", "confirmed"] },
                sensitivity: { type: "string", enum: ["normal", "private", "financial", "health", "intimate"] },
                valid_from: { type: "string", description: "YYYY-MM-DD" },
                valid_to: { type: "string", description: "YYYY-MM-DD" },
                projects: { type: "array", items: { type: "string" }, description: "Project names to tag this memory with." },
                reason: { type: "string" },
              },
              required: ["quote"],
            },
          },
        },
        required: ["source", "ops"],
      },
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false },
    },
    {
      name: "history",
      title: "Memory history",
      description: "Every version of one memory, with who changed it, when and why.",
      inputSchema: {
        type: "object",
        properties: { claim_id: { type: "string" } },
        required: ["claim_id"],
      },
      annotations: { readOnlyHint: true, openWorldHint: false },
    },
    {
      name: "open_questions",
      title: "Memories worth checking",
      description: "Memories that might be out of date (older than their predicate allows) or that conflict with another value for a single-valued fact. Ask the user about these when it fits the conversation. If something changed, propose op \"supersede\" or \"retract\" with its claim_id as target_id; if it's still true, tell them they can tap Still true in Brainch.",
      inputSchema: {
        type: "object",
        properties: { limit: { type: "integer", minimum: 1, maximum: 50, default: 10 } },
      },
      annotations: { readOnlyHint: true, openWorldHint: false },
    },
  ];
}

// ---------------------------------------------------------------------------
// HTTP plumbing
// ---------------------------------------------------------------------------

function json(body: unknown, status = 200, extra: Record<string, string> = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json", ...extra },
  });
}

function unauthorized() {
  return json({ error: "unauthorized" }, 401, {
    "WWW-Authenticate": `Bearer resource_metadata="${RESOURCE_METADATA_URL}"`,
  });
}

function rpcResult(id: unknown, result: unknown) {
  return { jsonrpc: "2.0", id, result };
}
function rpcError(id: unknown, code: number, message: string) {
  return { jsonrpc: "2.0", id, error: { code, message } };
}
function toolText(payload: unknown, isError = false) {
  return { content: [{ type: "text", text: typeof payload === "string" ? payload : JSON.stringify(payload) }], isError };
}

// ---------------------------------------------------------------------------
// Tool calls
// ---------------------------------------------------------------------------

// Records what a read showed the agent (for the app's "last read by"), then returns it.
// deno-lint-ignore no-explicit-any
function logged(db: any, tool: string, kind: ReadKind, args: Json, out: unknown) {
  logRead(db, tool, readIds(kind, args, out));
  return toolText(out);
}

// deno-lint-ignore no-explicit-any
async function callTool(db: any, name: string, args: Json) {
  if (name === "search") {
    if (!String(args.query ?? "").trim()) return toolText("query is required", true);
    return logged(db, name, "search", args, await searchMemories(db, args as { query: string }));
  }
  if (name === "get_entity") return logged(db, name, "entity", args, await getEntity(db, args.ref, args.depth ?? "brief"));
  if (name === "history") return logged(db, name, "history", args, await claimHistory(db, args.claim_id));
  if (name === "open_questions") return logged(db, name, "questions", args, await openQuestions(db, args.limit ?? 10));
  if (name === "propose") {
    const out = await proposeMemories(db, args.source ?? {}, args.ops, "mcp");
    // validation failures go back to the model so it can fix the proposal
    if (!out.ok) return toolText(`Rejected, nothing was saved: ${out.message}`, true);
    return toolText({ ...out.result, note: out.note });
  }
  return toolText(`Unknown tool: ${name}`, true);
}

// Operator sweep: embeds a few missing claims for every user with the service role (no RLS).
// Only reachable with the project's service role key as the bearer token; the app never sends it.
// Kept small per request because the free tier kills workers that use too much CPU; call it in
// a loop until remaining is 0.
async function backfillAll(max: number): Promise<{ embedded: number; remaining: number | null }> {
  const admin = createClient(SUPABASE_URL, SERVICE_ROLE_KEY!, { auth: { persistSession: false, autoRefreshToken: false } });
  let embedded = 0;
  if (canEmbed()) {
    const { data } = await admin.from("claims").select("id,text").is("embedding", null)
      .in("status", ["active", "pending"]).order("created_at", { ascending: false }).limit(max);
    for (const row of (data ?? []) as { id: string; text: string }[]) {
      const v = await embed(row.text).catch(() => null);
      if (!v) continue;
      const { error } = await admin.from("claims").update({ embedding: v }).eq("id", row.id).is("embedding", null);
      if (!error) embedded++;
    }
  }
  return { embedded, remaining: await missingEmbeddings(admin) };
}

function sameSecret(a: string, b: string | undefined): boolean {
  if (!b || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

// How many of the caller's claims still have no embedding (agents only see normal ones).
// deno-lint-ignore no-explicit-any
async function missingEmbeddings(db: any): Promise<number | null> {
  const { count, error } = await db.from("claims").select("id", { count: "exact", head: true })
    .is("embedding", null).in("status", ["active", "pending"]);
  return error ? null : count;
}

// Per-user limits, counted in the database so every worker shares them. Generous for a person
// and their agents, tight enough that a runaway loop or a leaked token can't hammer the engine.
const LIMITS: Record<string, [number, number]> = { // bucket: [max calls, window seconds]
  "mcp": [120, 60],
  "mcp:propose": [30, 60],
  "mcp:day": [3000, 86_400],
  "backfill": [30, 60],
};

// Returns a message when the caller is over a limit, null when the call may go ahead.
// deno-lint-ignore no-explicit-any
async function overLimit(db: any, tool: string | null): Promise<string | null> {
  const buckets = tool === null ? ["backfill"] : ["mcp", "mcp:day", ...(tool === "propose" ? ["mcp:propose"] : [])];
  const over = await takeLimits(db, buckets.map((b) => [b, LIMITS[b][0], LIMITS[b][1]] as [string, number, number]));
  if (!over) return null;
  return over.windowS >= 86_400
    ? "Rate limit: too many Brainch calls today. Try again tomorrow."
    : `Rate limit: too many Brainch calls in the last minute. Wait a minute and try again.`;
}

// deno-lint-ignore no-explicit-any
async function handle(db: any, msg: Json) {
  const id = msg.id;
  const method = msg.method as string;
  const params = (msg.params ?? {}) as Json;

  switch (method) {
    case "initialize": {
      const requested = String(params.protocolVersion ?? "");
      return rpcResult(id, {
        protocolVersion: SUPPORTED_PROTOCOLS.includes(requested) ? requested : SUPPORTED_PROTOCOLS[0],
        capabilities: { tools: { listChanged: false } },
        serverInfo: SERVER_INFO,
        instructions: INSTRUCTIONS,
      });
    }
    case "ping":
      return rpcResult(id, {});
    case "tools/list": {
      const rows = await predicates(db);
      const list = tools(rows.map((r) => r.key));
      const propose = list.find((t) => t.name === "propose")!;
      propose.description += " Predicates: " + describePredicates(rows) + ".";
      return rpcResult(id, { tools: list });
    }
    case "tools/call": {
      try {
        const name = String(params.name);
        const limited = await overLimit(db, name);
        if (limited) return rpcResult(id, toolText(limited, true));
        return rpcResult(id, await callTool(db, name, (params.arguments ?? {}) as Json));
      } catch (e) {
        if (e instanceof AuthError || isAuthError(e as { code?: string })) throw new AuthError();
        return rpcResult(id, toolText(`Error: ${(e as Error).message ?? String(e)}`, true));
      }
    }
    default:
      if (id === undefined) return null; // notifications (e.g. notifications/initialized) get no reply
      return rpcError(id, -32601, `Method not found: ${method}`);
  }
}

Deno.serve(async (req) => {
  const url = new URL(req.url);
  if (req.method === "OPTIONS") return new Response(null, { headers: CORS });

  // Protected resource metadata (RFC 9728). Claude follows the pointer in the 401.
  if (url.pathname.endsWith("/.well-known/oauth-protected-resource")) {
    return json({
      resource: MCP_URL,
      authorization_servers: [`${SUPABASE_URL}/auth/v1`],
      bearer_methods_supported: ["header"],
      scopes_supported: ["openid", "email", "profile"],
      resource_name: "Brainch",
    });
  }

  const auth = req.headers.get("Authorization") ?? "";
  if (!/^Bearer\s+\S+/i.test(auth)) return unauthorized();

  const db = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
    global: { headers: { Authorization: auth } },
    auth: { persistSession: false, autoRefreshToken: false },
  });

  // Non-MCP helper for the app: POST /mcp/backfill embeds this user's claims that have none,
  // in batches until none are left or ~20 s pass. Call it again while `remaining` is above 0.
  if (req.method === "POST" && url.pathname.endsWith("/backfill")) {
    if (sameSecret(auth.replace(/^Bearer\s+/i, ""), SERVICE_ROLE_KEY)) {
      const n = Math.min(Math.max(Number(url.searchParams.get("n")) || 5, 1), 25);
      return json(await backfillAll(n));
    }
    const limited = await overLimit(db, null).catch((e) => {
      if (e instanceof AuthError) return "unauthorized";
      return null;
    });
    if (limited === "unauthorized") return unauthorized();
    if (limited) return json({ error: limited }, 429);
    const deadline = Date.now() + 20_000;
    let embedded = 0;
    while (Date.now() < deadline) {
      const n = await backfillEmbeddings(db, 50, deadline - Date.now());
      embedded += n;
      if (n === 0) break; // nothing left, or nothing could be embedded: don't spin
    }
    return json({ embedded, remaining: await missingEmbeddings(db) });
  }

  if (req.method === "GET") return json({ error: "this server does not open SSE streams" }, 405, { Allow: "POST" });
  if (req.method !== "POST") return json({ error: "method not allowed" }, 405, { Allow: "POST" });

  let body: unknown;
  try {
    body = await req.json();
  } catch {
    return json(rpcError(null, -32700, "Parse error"), 400);
  }

  try {
    if (Array.isArray(body)) {
      if (body.length > 20) return json(rpcError(null, -32600, "At most 20 messages per batch"), 400);
      const out = (await Promise.all(body.map((m) => handle(db, m as Json)))).filter((r) => r !== null);
      return out.length ? json(out) : new Response(null, { status: 202, headers: CORS });
    }
    const out = await handle(db, body as Json);
    return out ? json(out) : new Response(null, { status: 202, headers: CORS });
  } catch (e) {
    if (e instanceof AuthError || isAuthError(e as { code?: string; message?: string })) return unauthorized();
    return json(rpcError((body as Json)?.id ?? null, -32603, (e as Error).message ?? "Internal error"), 500);
  }
});
