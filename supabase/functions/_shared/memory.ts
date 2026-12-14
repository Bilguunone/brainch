// The memory operations both doors use: the MCP server (external agents) and the in-app chat.
// Every operation is ONE database rpc made with the caller's client, so RLS and the SQL functions
// decide everything: the agent ceiling, Inbox routing and Auto-add.

// deno-lint-ignore-file no-explicit-any
type Db = any;
export type Json = Record<string, unknown>;

export const EMBED_BUDGET_MS = 800; // cold model load can be slow: fall back to keywords instead of waiting
export const BACKFILL_BUDGET_MS = 4_000; // per search: embed what fits, the next search picks up the rest

export class AuthError extends Error {}

export function isAuthError(e: { code?: string; message?: string } | null) {
  return !!e && (e.code === "PGRST301" || e.code === "PGRST302" || /jwt/i.test(e.message ?? ""));
}

// ---------------------------------------------------------------------------
// Embeddings: gte-small runs inside the edge runtime, so no third party sees memories.
// ---------------------------------------------------------------------------

const SupabaseAI = (globalThis as any).Supabase?.ai;
let embedSession: { run: (t: string, o: Json) => Promise<number[]> } | null = null;

export function canEmbed() {
  return !!SupabaseAI;
}

export async function embed(text: string): Promise<string | null> {
  if (!SupabaseAI) return null;
  embedSession ??= new SupabaseAI.Session("gte-small");
  const out = await embedSession!.run(text, { mean_pool: true, normalize: true });
  return `[${Array.from(out).join(",")}]`;
}

export function withBudget<T>(p: Promise<T>, ms: number): Promise<T | null> {
  return Promise.race([p.catch(() => null), new Promise<null>((r) => setTimeout(() => r(null), ms))]);
}

// Fill in embeddings that are missing (app writes, imports, or writes that hit the cold-start
// budget). Stops at `max` rows or when `budgetMs` runs out, so a search never holds the worker long.
export async function backfillEmbeddings(db: Db, max = 20, budgetMs = BACKFILL_BUDGET_MS): Promise<number> {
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

// ---------------------------------------------------------------------------
// Predicates (the curated vocabulary), cached for five minutes per worker.
// ---------------------------------------------------------------------------

export type Predicate = { key: string; label: string; value_type: string; cardinality: string; enum_values: string[] | null };
let predicateCache: { at: number; rows: Predicate[] } | null = null;

export async function predicates(db: Db): Promise<Predicate[]> {
  if (!predicateCache || Date.now() - predicateCache.at > 5 * 60_000) {
    const { data, error } = await db.from("predicates").select("key,label,value_type,cardinality,enum_values").order("key");
    if (error) throw error;
    predicateCache = { at: Date.now(), rows: data };
  }
  return predicateCache.rows;
}

export function describePredicates(rows: Predicate[]): string {
  return rows
    .map((r) => `${r.key} (${r.value_type}${r.enum_values ? ": " + r.enum_values.join("/") : ""}, ${r.cardinality})`)
    .join("; ");
}

// ---------------------------------------------------------------------------
// Operations
// ---------------------------------------------------------------------------

const UUID_ONLY = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export const MAX_QUERIES = 6;

// A project scope given as an id or a name. A name that matches nothing (or several) scopes nothing.
export async function projectId(db: Db, ref: unknown): Promise<string | null> {
  if (typeof ref !== "string" || !ref.trim()) return null;
  if (UUID_ONLY.test(ref.trim())) return ref.trim();
  const { data } = await db.rpc("find_project", { p_project: ref.trim(), p_repo: null, p_folder: null });
  return data?.[0]?.project_id ?? null;
}

// The query plus up to five more phrasings or hypotheses, deduplicated.
export function queryList(query: unknown, queries: unknown): string[] {
  const all = [query, ...(Array.isArray(queries) ? queries : [])]
    .filter((q): q is string => typeof q === "string" && !!q.trim()).map((q) => q.trim().slice(0, 300));
  return [...new Set(all)].slice(0, MAX_QUERIES);
}

// Reciprocal-rank fusion over several result lists, keyed by claim id.
// deno-lint-ignore no-explicit-any
export function fuseResults(lists: any[][], limit: number): any[] {
  // deno-lint-ignore no-explicit-any
  const byId = new Map<string, { row: any; score: number; hits: number }>();
  for (const list of lists) {
    list.forEach((row, rank) => {
      const hit = byId.get(row.claim_id) ?? { row, score: 0, hits: 0 };
      hit.score += 1 / (60 + rank + 1);
      hit.hits += 1;
      byId.set(row.claim_id, hit);
    });
  }
  return [...byId.values()].sort((a, b) => b.score - a.score).slice(0, limit)
    .map(({ row, score, hits }) => ({ ...row, score: Number(score.toFixed(5)), ...(lists.length > 1 ? { matched_queries: hits } : {}) }));
}

// One search, or several at once ("queries": hypotheses for a why-question), fused into one ranking.
export async function searchMemories(db: Db, args: { query: string; queries?: unknown; project?: unknown; limit?: unknown }) {
  const list = queryList(args.query, args.queries);
  if (!list.length) throw new Error("query is required");
  const limit = Math.min(Math.max(Number(args.limit ?? 10) || 10, 1), 50);
  const project = await projectId(db, args.project);
  if (args.project && !project) throw new Error(`project "${String(args.project)}" not found`);
  const vectors = await Promise.all(list.map((q) => withBudget(embed(q), EMBED_BUDGET_MS)));
  const lists = await Promise.all(list.map(async (q, i) => {
    const { data, error } = await db.rpc("search_claims", {
      p_query: q, p_embedding: vectors[i], p_project: project, p_limit: list.length > 1 ? Math.min(limit, 20) : limit,
    });
    if (error) {
      if (isAuthError(error)) throw new AuthError();
      throw error;
    }
    return data ?? [];
  }));
  // Fill up to 25 missing embeddings per search, after the response if the runtime allows it.
  const backfill = backfillEmbeddings(db, 25, BACKFILL_BUDGET_MS).catch(() => 0);
  (globalThis as any).EdgeRuntime?.waitUntil?.(backfill);
  return {
    semantic: vectors.some((v) => v !== null),
    ...(list.length > 1 ? { queries: list } : {}),
    results: fuseResults(lists, limit),
  };
}

export async function getEntity(db: Db, ref: unknown, depth: unknown = "brief") {
  const d = ["line", "brief", "full"].includes(String(depth)) ? String(depth) : "brief";
  const { data, error } = await db.rpc("get_entity", { p_ref: String(ref ?? ""), p_depth: d });
  if (error) {
    if (isAuthError(error)) throw new AuthError();
    throw error;
  }
  return data;
}

export async function claimHistory(db: Db, claimId: unknown) {
  const { data, error } = await db.rpc("claim_history", { p_claim: claimId });
  if (error) {
    if (isAuthError(error)) throw new AuthError();
    throw error;
  }
  return data;
}

export async function openQuestions(db: Db, limit: unknown = 10) {
  const { data, error } = await db.rpc("claim_checks", { p_limit: Math.min(Math.max(Number(limit ?? 10) || 10, 1), 50) });
  if (error) {
    if (isAuthError(error)) throw new AuthError();
    throw error;
  }
  return { questions: data };
}

// ---------------------------------------------------------------------------
// Read log: which memories a read put in front of an agent
// ---------------------------------------------------------------------------

export type ReadKind = "search" | "entity" | "history" | "questions" | "changes" | "project";
export type ReadIds = { entities: string[]; claims: string[] };

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
function pushId(list: string[], v: unknown) {
  if (typeof v === "string" && UUID_RE.test(v) && !list.includes(v.toLowerCase())) list.push(v.toLowerCase());
}

// The claim and entity ids a read returned. Shapes are the memory engine's own.
// deno-lint-ignore no-explicit-any
export function readIds(kind: ReadKind, input: Record<string, unknown>, output: any): ReadIds {
  const ids: ReadIds = { entities: [], claims: [] };
  if (!output || typeof output !== "object") return ids;
  switch (kind) {
    case "search":
      for (const r of output.results ?? []) {
        pushId(ids.claims, r?.claim_id);
        pushId(ids.entities, r?.entity_id);
      }
      break;
    case "entity":
      pushId(ids.entities, output.entity?.id);
      for (const c of output.claims ?? []) pushId(ids.claims, c?.id);
      for (const c of output.tagged ?? []) pushId(ids.claims, c?.id);
      for (const c of output.inbound ?? []) pushId(ids.claims, c?.id);
      for (const e of output.children ?? []) pushId(ids.entities, e?.id);
      for (const e of output.candidates ?? []) pushId(ids.entities, e?.id);
      break;
    case "history":
      pushId(ids.claims, input.claim_id);
      for (const v of output.versions ?? []) pushId(ids.claims, v?.id);
      break;
    case "changes":
      for (const c of output.changes ?? []) pushId(ids.claims, c?.claim_id);
      break;
    case "project": {
      const board = output.board ?? output;
      pushId(ids.entities, board?.project?.id);
      for (const k of ["decided", "hypotheses", "open", "next", "not_now", "context"]) {
        for (const c of board?.[k] ?? []) pushId(ids.claims, c?.id);
      }
      for (const r of output.related ?? []) {
        pushId(ids.claims, r?.claim_id);
        pushId(ids.entities, r?.entity_id);
      }
      break;
    }
    case "questions":
      for (const q of output.questions ?? []) {
        pushId(ids.claims, q?.claim_id);
        pushId(ids.entities, q?.entity_id);
      }
      break;
  }
  return ids;
}

// Logs one agent read for the app's "last read by" lines. Never fails the read it describes, and
// runs after the response when the runtime allows it.
export function logRead(db: Db, tool: string, ids: ReadIds): void {
  if (!ids.claims.length && !ids.entities.length) return;
  const p = Promise.resolve(db.rpc("log_read", { p_tool: tool, p_claim_ids: ids.claims, p_entity_ids: ids.entities }))
    .then(() => {}, () => {});
  (globalThis as any).EdgeRuntime?.waitUntil?.(p);
}

export type ProposeOutcome =
  | { ok: true; result: Json & { routed?: string; claims?: Json[] }; note: string; claimIds: string[] }
  | { ok: false; message: string };

const GUARDED = ["decided", "hypothesis", "open_question", "next_step"];

// Not-now guard: a project item that looks like something the user already cut comes back with that
// earlier decision and its reason, so the agent can say so instead of quietly re-proposing it.
async function notNowWarnings(db: Db, claims: Json[], vectors: Map<string, string | null>): Promise<Json[]> {
  const items = claims.filter((c) => GUARDED.includes(String(c.predicate))).slice(0, 5);
  if (!items.length) return [];
  const { data: rows } = await db.from("claims").select("id,entity_id,text").in("id", items.map((c) => c.id));
  const out: Json[] = [];
  for (const r of (rows ?? []) as { id: string; entity_id: string; text: string }[]) {
    const { data } = await db.rpc("not_now_matches", {
      p_project: r.entity_id, p_text: r.text, p_embedding: vectors.get(r.text) ?? null, p_limit: 2,
    });
    if (data?.length) out.push({ claim_id: r.id, text: r.text, earlier_not_now: data });
  }
  return out;
}

// Validation failures come back as { ok: false } so the model can fix its proposal and retry.
export async function proposeMemories(db: Db, source: unknown, ops: unknown, client: string): Promise<ProposeOutcome> {
  const list = Array.isArray(ops) ? (ops as Json[]) : [];
  // embed on write (in parallel, within budget) so reads never pay for it
  const vectors = await Promise.all(
    list.map((o) => (typeof o.text === "string" ? withBudget(embed(o.text), EMBED_BUDGET_MS * 2) : Promise.resolve(null))),
  );
  const withVectors = list.map((o, i) => (vectors[i] ? { ...o, embedding: JSON.parse(vectors[i]!) } : o));
  const { data, error } = await db.rpc("propose", { p_source: source ?? {}, p_ops: withVectors, p_client: client });
  if (error) {
    if (isAuthError(error)) throw new AuthError();
    return { ok: false, message: error.message ?? String(error) };
  }
  const routed = (data as { routed?: string })?.routed;
  const note = routed === "landed" ? "Saved to the user's Brainch memory (Auto-add is on)."
    : routed === "mixed" ? "Partly saved (Auto-add is on); claims with status pending wait in the user's Inbox."
    : "Waiting in the user's Brainch Inbox until they keep it.";
  const claims = ((data as { claims?: Json[] })?.claims ?? []) as Json[];
  const byText = new Map<string, string | null>();
  list.forEach((o, i) => typeof o.text === "string" && byText.set(o.text.trim(), vectors[i]));
  const warnings = await notNowWarnings(db, claims, byText).catch(() => []);
  const result = warnings.length
    ? { ...data, not_now_warnings: warnings,
        not_now_note: "These look like things the user already put under Not now. Tell them, with the earlier reason, and ask before going further." }
    : data;
  return { ok: true, result, note, claimIds: claims.map((c) => String(c.id)) };
}

// ---------------------------------------------------------------------------
// Per-user limits, counted in the database so every worker shares them.
// ---------------------------------------------------------------------------

// Takes one hit from each bucket. Returns the first bucket that is over its limit, or null.
// A limiter failure never locks the user out; an auth failure throws AuthError.
export async function takeLimits(db: Db, buckets: [string, number, number][]): Promise<{ bucket: string; windowS: number } | null> {
  for (const [bucket, max, windowS] of buckets) {
    const { data, error } = await db.rpc("rate_limit_take", { p_bucket: bucket, p_max: max, p_window_s: windowS });
    if (error) {
      if (isAuthError(error)) throw new AuthError();
      continue;
    }
    if (data === false) return { bucket, windowS };
  }
  return null;
}
