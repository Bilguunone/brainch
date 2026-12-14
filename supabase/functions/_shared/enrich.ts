// Save-time enrichment: for each new memory, a cheap model lists what in the person's life it could
// affect later ("tall keyboard" -> desk posture, wrists, shoulders, back). Search and what_changed
// match those words and their vector, so a later "why does my back hurt" can reach the purchase.
//
// Only Shared and Private memories are sent to the model. Health, money and intimate ones are
// skipped (marked enriched with no tags): they are usually the symptom side, which the question
// itself names, and they shouldn't leave the database for a background job.
//
// Reads go through the caller's client (row-level security decides what may be enriched); the
// derived columns are written with the service role, because clients can't update claims.

import { embed, withBudget } from "./memory.ts";

// deno-lint-ignore no-explicit-any
type Db = any;

const API_KEY = Deno.env.get("ANTHROPIC_API_KEY");
const MODEL = Deno.env.get("BRAINCH_ENRICH_MODEL") ?? "claude-haiku-5-5";
const SENT = ["normal", "private"];
const BATCH = 10; // 25 at once (one call plus 25 embeddings) overruns the free tier worker

export function canEnrich() {
  return !!API_KEY && Deno.env.get("BRAINCH_ENRICH") !== "off";
}

export const ENRICH_PROMPT = `You tag personal memories with what they could affect later in the person's life, so that a future question about an effect can find its cause.

For each memory, list up to 8 short lowercase phrases (one to three words) naming plausible downstream effects or areas it touches: body parts and health (posture, back, wrists, sleep, energy, skin, digestion), mood and stress, money, routines and habits, relationships, work and focus, home, travel. Think one step ahead: a new chair touches posture and back; moving city touches commute, sleep, friendships; a new job touches stress, schedule, income.

Use an empty list when a memory can't plausibly affect the person (a fact about someone else, a fixed date, a trivia note). Don't repeat words already in the memory unless they are the effect. No sentences.`;

const SCHEMA = {
  type: "object",
  properties: {
    items: {
      type: "array",
      items: {
        type: "object",
        properties: {
          n: { type: "integer" },
          affects: { type: "array", items: { type: "string" } },
        },
        required: ["n", "affects"],
        additionalProperties: false,
      },
    },
  },
  required: ["items"],
  additionalProperties: false,
};

export type Usage = { input_tokens: number; output_tokens: number };
type Row = { id: string; text: string; predicate: string; sensitivity: string };

export function cleanAffects(raw: unknown): string[] {
  if (!Array.isArray(raw)) return [];
  const out: string[] = [];
  for (const v of raw) {
    if (typeof v !== "string") continue;
    const t = v.toLowerCase().replace(/\s+/g, " ").trim().slice(0, 40);
    if (t && !out.includes(t)) out.push(t);
    if (out.length === 8) break;
  }
  return out;
}

// One model call for up to BATCH memories. Returns tags by row index, and what it cost in tokens.
export async function tagAffects(rows: { text: string; predicate: string }[]): Promise<{ tags: string[][]; usage: Usage }> {
  const list = rows.map((r, i) => `${i + 1}. [${r.predicate}] ${r.text.replace(/\s+/g, " ").slice(0, 400)}`).join("\n");
  // Plain HTTP keeps the SDK out of the mcp worker, which runs on the free tier's tight budget.
  const res = await fetch("https://api.anthropic.com/v1/messages", {
    method: "POST",
    headers: { "content-type": "application/json", "x-api-key": API_KEY!, "anthropic-version": "2023-06-01" },
    body: JSON.stringify({
      model: MODEL,
      max_tokens: 4_000,
      system: ENRICH_PROMPT,
      messages: [{ role: "user", content: `<memories>\n${list}\n</memories>` }],
      output_config: { effort: "low", format: { type: "json_schema", schema: SCHEMA } },
    }),
  });
  // deno-lint-ignore no-explicit-any
  const msg: any = await res.json();
  if (!res.ok) throw new Error(`enrichment call failed: ${res.status} ${msg?.error?.message ?? ""}`);
  const usage = { input_tokens: msg.usage?.input_tokens ?? 0, output_tokens: msg.usage?.output_tokens ?? 0 };
  const tags: string[][] = rows.map(() => []);
  if (msg.stop_reason === "refusal") return { tags, usage };
  const text = (msg.content ?? []).filter((b: { type: string }) => b.type === "text").map((b: { text: string }) => b.text).join("");
  try {
    for (const it of JSON.parse(text).items ?? []) {
      const i = Number(it.n) - 1;
      if (i >= 0 && i < rows.length) tags[i] = cleanAffects(it.affects);
    }
  } catch {
    // unparseable output: leave the batch untagged, it is retried by the next sweep
    throw new Error("enrichment output was not JSON");
  }
  return { tags, usage };
}

// Tags up to `max` of the caller's untagged memories. Returns how many were tagged and the tokens used.
export async function enrichPending(db: Db, admin: Db, max = BATCH, ids?: string[]): Promise<{ tagged: number; usage: Usage }> {
  const usage = { input_tokens: 0, output_tokens: 0 };
  if (!canEnrich() || !admin) return { tagged: 0, usage };
  let q = db.from("claims").select("id,text,predicate,sensitivity").is("enriched_at", null)
    .in("status", ["active", "pending"]).neq("op", "retract").order("created_at", { ascending: false }).limit(Math.min(max, BATCH));
  if (ids?.length) q = q.in("id", ids);
  const { data, error } = await q;
  if (error || !data?.length) return { tagged: 0, usage };
  const rows = data as Row[];

  const skip = rows.filter((r) => !SENT.includes(r.sensitivity));
  if (skip.length) await admin.from("claims").update({ enriched_at: new Date().toISOString() }).in("id", skip.map((r) => r.id));
  const send = rows.filter((r) => SENT.includes(r.sensitivity));
  if (!send.length) return { tagged: 0, usage };

  const out = await tagAffects(send);
  usage.input_tokens += out.usage.input_tokens;
  usage.output_tokens += out.usage.output_tokens;
  let tagged = 0;
  for (let i = 0; i < send.length; i++) {
    const affects = out.tags[i];
    const vec = affects.length ? await withBudget(embed(affects.join(", ")), 2_000) : null;
    const { error: e } = await admin.from("claims").update({
      affects: affects.length ? affects : null,
      affects_embedding: vec ? JSON.parse(vec) : null,
      enriched_at: new Date().toISOString(),
    }).eq("id", send[i].id);
    if (!e && affects.length) tagged++;
  }
  console.log(JSON.stringify({ enrich: { model: MODEL, memories: send.length, tagged, ...usage } }));
  return { tagged, usage };
}

// Runs after the response when the runtime allows it, so a write never waits on the model.
export function enrichLater(db: Db, admin: Db, ids: string[]) {
  if (!ids.length || !canEnrich() || !admin) return;
  const p = enrichPending(db, admin, BATCH, ids).catch((e) => console.error("enrich", (e as Error).message));
  // deno-lint-ignore no-explicit-any
  (globalThis as any).EdgeRuntime?.waitUntil?.(p);
}
