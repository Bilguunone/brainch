// Brainch MCP server: one Supabase edge function, stateless streamable HTTP (JSON responses).
// 5 tools: search, get_entity, propose, history, open_questions. Every tool call is ONE database rpc.
//
// Auth: Supabase Auth's OAuth 2.1 server issues the tokens. This function only forwards the
// bearer token to PostgREST, so RLS + the SQL functions decide everything (including the
// agent ceiling and "agents go to the Inbox" unless the user turned on Auto-add).

import { createClient } from "npm:@supabase/supabase-js@2";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SUPABASE_ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
// Public URL of this function exactly as users paste it into Claude / ChatGPT.
const MCP_URL = Deno.env.get("BRAINCH_MCP_URL") ?? `${SUPABASE_URL}/functions/v1/mcp`;
const RESOURCE_METADATA_URL = `${MCP_URL}/.well-known/oauth-protected-resource`;

const SUPPORTED_PROTOCOLS = ["2025-11-25", "2025-06-18", "2025-03-26"];
const SERVER_INFO = { name: "brainch", version: "0.2.0" };
const EMBED_BUDGET_MS = 800; // cold model load can be slow: fall back to keywords instead of waiting
const BACKFILL_BUDGET_MS = 4_000; // per search: embed what fits, the next search picks up the rest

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
Don't save throwaway chatter, opt-outs ("don't save this", "off the record"), hypotheticals, or raw secrets.`;

type Json = Record<string, unknown>;

let predicateCache: { at: number; rows: { key: string; label: string; value_type: string; cardinality: string; enum_values: string[] | null }[] } | null = null;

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
// Embeddings: gte-small runs inside the edge runtime, so no third party sees memories.
// ---------------------------------------------------------------------------

// deno-lint-ignore no-explicit-any
const SupabaseAI = (globalThis as any).Supabase?.ai;
let embedSession: { run: (t: string, o: Json) => Promise<number[]> } | null = null;

async function embed(text: string): Promise<string | null> {
  if (!SupabaseAI) return null;
  embedSession ??= new SupabaseAI.Session("gte-small");
  const out = await embedSession!.run(text, { mean_pool: true, normalize: true });
  return `[${Array.from(out).join(",")}]`;
}

function withBudget<T>(p: Promise<T>, ms: number): Promise<T | null> {
  return Promise.race([p.catch(() => null), new Promise<null>((r) => setTimeout(() => r(null), ms))]);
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

function isAuthError(e: { code?: string; message?: string } | null) {
  return !!e && (e.code === "PGRST301" || e.code === "PGRST302" || /jwt/i.test(e.message ?? ""));
}

class AuthError extends Error {}

// ---------------------------------------------------------------------------
// Tool calls
// ---------------------------------------------------------------------------

// deno-lint-ignore no-explicit-any
async function callTool(db: any, name: string, args: Json) {
  if (name === "search") {
    const query = String(args.query ?? "").trim();
    if (!query) return toolText("query is required", true);
    const vec = await withBudget(embed(query), EMBED_BUDGET_MS);
    const { data, error } = await db.rpc("search_claims", {
      p_query: query,
      p_embedding: vec,
      p_project: args.project ?? null,
      p_limit: args.limit ?? 10,
    });
    if (error) throw error;
    // Start the backfill unconditionally: with optional chaining on waitUntil, its argument was
    // never evaluated when EdgeRuntime wasn't on globalThis, so missing embeddings never filled.
    // Fill up to 25 per search (was 5, which took 50+ searches to cover a few hundred memories).
    const backfill = backfillEmbeddings(db, 25, BACKFILL_BUDGET_MS).catch(() => 0);
    // deno-lint-ignore no-explicit-any
    (globalThis as any).EdgeRuntime?.waitUntil?.(backfill);
    return toolText({ semantic: vec !== null, results: data });
  }

  if (name === "get_entity") {
    const { data, error } = await db.rpc("get_entity", { p_ref: String(args.ref ?? ""), p_depth: args.depth ?? "brief" });
    if (error) throw error;
    return toolText(data);
  }

  if (name === "propose") {
    const ops = Array.isArray(args.ops) ? (args.ops as Json[]) : [];
    // embed on write (in parallel, within budget) so reads never pay for it
    const vectors = await Promise.all(
      ops.map((o) => (typeof o.text === "string" ? withBudget(embed(o.text), EMBED_BUDGET_MS * 2) : Promise.resolve(null))),
    );
    const withVectors = ops.map((o, i) => (vectors[i] ? { ...o, embedding: JSON.parse(vectors[i]!) } : o));
    const { data, error } = await db.rpc("propose", { p_source: args.source ?? {}, p_ops: withVectors, p_client: "mcp" });
    if (error) {
      if (isAuthError(error)) throw new AuthError();
      // validation failures go back to the model so it can fix the proposal
      return toolText(`Rejected, nothing was saved: ${error.message}`, true);
    }
    const routed = (data as { routed?: string })?.routed;
    const note = routed === "landed" ? "Saved to the user's Brainch memory (Auto-add is on)."
      : routed === "mixed" ? "Partly saved (Auto-add is on); claims with status pending wait in the user's Inbox."
      : "Waiting in the user's Brainch Inbox until they keep it.";
    return toolText({ ...data, note });
  }

  if (name === "history") {
    const { data, error } = await db.rpc("claim_history", { p_claim: args.claim_id });
    if (error) throw error;
    return toolText(data);
  }

  if (name === "open_questions") {
    const { data, error } = await db.rpc("claim_checks", { p_limit: Math.min(Number(args.limit ?? 10) || 10, 50) });
    if (error) throw error;
    return toolText({ questions: data });
  }

  return toolText(`Unknown tool: ${name}`, true);
}

// Fill in embeddings that are missing (app writes, imports, or writes that hit the cold-start
// budget). Stops at `max` rows or when `budgetMs` runs out, so a search never holds the worker long.
// deno-lint-ignore no-explicit-any
async function backfillEmbeddings(db: any, max = 20, budgetMs = BACKFILL_BUDGET_MS): Promise<number> {
  if (!SupabaseAI) return 0;
  const deadline = Date.now() + budgetMs;
  const { data, error } = await db.from("claims").select("id,text").is("embedding", null)
    .in("status", ["active", "pending"]).order("created_at", { ascending: false }).limit(max);
  if (error || !data?.length) return 0;
  const items = [];
  for (const row of data as { id: string; text: string }[]) {
    if (Date.now() > deadline) break;
    const v = await embed(row.text).catch(() => null);
    if (v) items.push({ id: row.id, embedding: JSON.parse(v) });
  }
  if (!items.length) return 0;
  const { data: n } = await db.rpc("set_embeddings", { p_items: items });
  return n ?? 0;
}

// Operator sweep: embeds a few missing claims for every user with the service role (no RLS).
// Only reachable with the project's service role key as the bearer token; the app never sends it.
// Kept small per request because the free tier kills workers that use too much CPU; call it in
// a loop until remaining is 0.
async function backfillAll(max: number): Promise<{ embedded: number; remaining: number | null }> {
  const admin = createClient(SUPABASE_URL, SERVICE_ROLE_KEY!, { auth: { persistSession: false, autoRefreshToken: false } });
  let embedded = 0;
  if (SupabaseAI) {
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

// deno-lint-ignore no-explicit-any
async function predicateKeys(db: any): Promise<string[]> {
  if (!predicateCache || Date.now() - predicateCache.at > 5 * 60_000) {
    const { data, error } = await db.from("predicates").select("key,label,value_type,cardinality,enum_values").order("key");
    if (error) throw error;
    predicateCache = { at: Date.now(), rows: data };
  }
  return predicateCache.rows.map((r) => r.key);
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
  for (const b of buckets) {
    const [max, windowS] = LIMITS[b];
    const { data, error } = await db.rpc("rate_limit_take", { p_bucket: b, p_max: max, p_window_s: windowS });
    if (error) {
      if (isAuthError(error)) throw new AuthError();
      continue; // never lock the user out because the limiter itself failed
    }
    if (data === false) {
      return windowS >= 86_400
        ? "Rate limit: too many Brainch calls today. Try again tomorrow."
        : `Rate limit: too many Brainch calls in the last minute. Wait a minute and try again.`;
    }
  }
  return null;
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
      const preds = await predicateKeys(db);
      const rows = predicateCache!.rows;
      const list = tools(preds);
      const propose = list.find((t) => t.name === "propose")!;
      propose.description += " Predicates: " + rows
        .map((r) => `${r.key} (${r.value_type}${r.enum_values ? ": " + r.enum_values.join("/") : ""}, ${r.cardinality})`)
        .join("; ") + ".";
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
