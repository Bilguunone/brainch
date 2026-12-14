// Evidence and navigation for one answer.
//
// Retrieval candidates are every claim and entity id a tool actually returned to the model (or the
// user attached). Citations are the subset the model says it used, via the `cite` tool, in its
// order of relevance. A citation must be a candidate AND still be readable by the chat agent (or
// be the exact memory the user attached), so nothing is inferred from keyword overlap and no
// neighbours sneak in. Pure functions; the database checks happen in the caller.

export type Ids = { entities: string[]; claims: string[] };
export type References = { entities: { id: string }[]; claims: { id: string; entity_id: string }[] };
export type Action =
  | { type: "open_topic"; entity_id: string; label: string }
  | { type: "review_inbox"; label: string };

export const ACTION_TYPES = ["open_topic", "review_inbox"] as const; // the allowlist
export const MAX_CITED_CLAIMS = 12;
export const MAX_CITED_ENTITIES = 6;
export const MAX_OPEN_TOPICS = 2;

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const isId = (v: unknown): v is string => typeof v === "string" && UUID.test(v);

export function emptyIds(): Ids {
  return { entities: [], claims: [] };
}
export function emptyRefs(): References {
  return { entities: [], claims: [] };
}

function push(list: string[], v: unknown) {
  if (isId(v) && !list.includes(v.toLowerCase())) list.push(v.toLowerCase());
}

export function mergeIds(into: Ids, from: Ids): Ids {
  from.entities.forEach((v) => push(into.entities, v));
  from.claims.forEach((v) => push(into.claims, v));
  return into;
}

// The ids a tool result put in front of the model. Shapes are the memory engine's own.
// deno-lint-ignore no-explicit-any
export function candidatesFrom(tool: string, input: Record<string, unknown>, output: any): Ids {
  const ids = emptyIds();
  if (!output || typeof output !== "object") return ids;
  switch (tool) {
    case "search_memories":
      for (const r of output.results ?? []) {
        push(ids.claims, r?.claim_id);
        push(ids.entities, r?.entity_id);
      }
      break;
    case "get_entity":
      push(ids.entities, output.entity?.id);
      for (const c of output.claims ?? []) push(ids.claims, c?.id);
      for (const c of output.tagged ?? []) push(ids.claims, c?.id);
      for (const c of output.inbound ?? []) push(ids.claims, c?.id);
      for (const e of output.children ?? []) push(ids.entities, e?.id);
      for (const e of output.candidates ?? []) push(ids.entities, e?.id);
      break;
    case "memory_history":
      push(ids.claims, input.claim_id);
      for (const v of output.versions ?? []) push(ids.claims, v?.id);
      break;
    case "open_questions":
      for (const q of output.questions ?? []) {
        push(ids.claims, q?.claim_id);
        push(ids.entities, q?.entity_id);
      }
      break;
  }
  return ids;
}

// What the model asked to cite, cut down to candidates, deduplicated, in its order.
export function requestedCitations(input: Record<string, unknown>, candidates: Ids): Ids & { rejected: number } {
  const want = emptyIds();
  const asList = (v: unknown) => (Array.isArray(v) ? v : []);
  asList(input.claim_ids).forEach((v) => push(want.claims, v));
  asList(input.entity_ids).forEach((v) => push(want.entities, v));
  const claims = want.claims.filter((c) => candidates.claims.includes(c)).slice(0, MAX_CITED_CLAIMS);
  const entities = want.entities.filter((e) => candidates.entities.includes(e)).slice(0, MAX_CITED_ENTITIES);
  const rejected = asList(input.claim_ids).length + asList(input.entity_ids).length - claims.length - entities.length;
  return { claims, entities, rejected: Math.max(rejected, 0) };
}

// Adds newly verified citations to the running snapshot, keeping earlier ones first. A cited
// claim's entity joins the entity list only when that entity is itself readable (visible).
export function addCitations(
  snapshot: References,
  claims: { id: string; entity_id: string }[],
  entities: string[],
  visibleEntities: Set<string>,
): References {
  for (const c of claims) {
    if (!snapshot.claims.some((x) => x.id === c.id)) snapshot.claims.push({ id: c.id, entity_id: c.entity_id });
  }
  const order = [...entities, ...claims.map((c) => c.entity_id)];
  for (const e of order) {
    if (visibleEntities.has(e) && !snapshot.entities.some((x) => x.id === e)) snapshot.entities.push({ id: e });
  }
  return snapshot;
}

// Allowlisted, validated navigation. open_topic only for a cited, visible entity (label from its
// real name); review_inbox only when this answer left memories waiting in the Inbox. Nothing here
// writes anything: the app only navigates.
export function buildActions(
  openTopics: string[],
  refs: References,
  names: Map<string, string>,
  pendingSaved: number,
): Action[] {
  const out: Action[] = [];
  for (const id of openTopics) {
    if (out.length >= MAX_OPEN_TOPICS) break;
    const name = names.get(id);
    if (!name || !refs.entities.some((e) => e.id === id)) continue;
    if (out.some((a) => a.type === "open_topic" && a.entity_id === id)) continue;
    out.push({ type: "open_topic", entity_id: id, label: `Explore ${name.length > 32 ? name.slice(0, 31) + "…" : name}` });
  }
  if (pendingSaved > 0) out.push({ type: "review_inbox", label: "Review memories" });
  return out;
}

// Only these fields of a propose result go to the app; never the raw tool output.
// deno-lint-ignore no-explicit-any
export function memoriesEvent(result: any) {
  const claims = Array.isArray(result?.claims) ? result.claims : [];
  return {
    source_id: typeof result?.source_id === "string" ? result.source_id : null,
    routed: ["inbox", "landed", "mixed"].includes(result?.routed) ? result.routed : "inbox",
    claims: claims.map((c: Record<string, unknown>) => ({
      id: c.id, op: c.op, predicate: c.predicate, text: c.text, status: c.status === "active" ? "active" : "pending",
    })),
  };
}

export function pendingCount(memories: ReturnType<typeof memoriesEvent>[]) {
  return memories.reduce((n, m) => n + m.claims.filter((c: { status: string }) => c.status === "pending").length, 0);
}
