// Project work context and cause-finding, shared by the MCP server and the in-app chat.
// Each call is one or two database rpcs with the caller's client, so row-level security and the SQL
// functions decide what the caller sees and where writes go.

import {
  AuthError, EMBED_BUDGET_MS, embed, isAuthError, type Json, projectId, proposeMemories, type ProposeOutcome, withBudget,
} from "./memory.ts";

// deno-lint-ignore no-explicit-any
type Db = any;

async function rpc(db: Db, fn: string, args: Json) {
  const { data, error } = await db.rpc(fn, args);
  if (error) {
    if (isAuthError(error)) throw new AuthError();
    throw new Error(error.message ?? String(error));
  }
  return data;
}

const str = (v: unknown, max = 300) => (typeof v === "string" && v.trim() ? v.trim().slice(0, max) : null);
const DAY = /^\d{4}-\d{2}-\d{2}$/;

// What started, stopped or changed in the months before a date, ranked against `about`.
export async function whatChanged(db: Db, args: Json) {
  const before = str(args.before, 10);
  if (before && !DAY.test(before)) throw new Error("before must be YYYY-MM-DD");
  const about = str(args.about, 300);
  const vec = about ? await withBudget(embed(about), EMBED_BUDGET_MS) : null;
  const project = await projectId(db, args.project);
  return await rpc(db, "what_changed", {
    p_before: before, p_days: Math.min(Math.max(Number(args.days ?? 365) || 365, 1), 3650),
    p_embedding: vec, p_project: project, p_limit: Math.min(Math.max(Number(args.limit ?? 30) || 30, 1), 100),
  });
}

// Everything needed to pick a project up cold: the board, the latest handoff, the work log since,
// the git pointer, and memories from elsewhere that bear on what's open (preferences, lessons).
export async function resume(db: Db, args: Json) {
  const out = await rpc(db, "resume_project", {
    p_project: str(args.project, 120), p_repo: str(args.repo), p_folder: str(args.folder),
    p_log_limit: Math.min(Math.max(Number(args.log_limit ?? 30) || 30, 1), 200),
  });
  if (!out?.found) return out;
  const b = out.board ?? {};
  const focus = [out.handoff?.next, out.handoff?.goal, ...(b.open ?? []).slice(0, 3).map((o: Json) => o.text)]
    .filter((t) => typeof t === "string" && t).join(". ").slice(0, 300);
  if (focus) {
    const vec = await withBudget(embed(focus), EMBED_BUDGET_MS);
    const { data } = await db.rpc("search_claims", { p_query: focus, p_embedding: vec, p_project: null, p_limit: 15 });
    out.related = ((data ?? []) as Json[])
      .filter((r) => r.entity_id !== b.project?.id && ["lesson", "prefers", "rejects", "pattern", "decided", "values", "constraint"].includes(String(r.predicate)))
      .slice(0, 6)
      .map((r) => ({ claim_id: r.claim_id, entity_id: r.entity_id, about: r.entity_name, predicate: r.predicate, text: r.text }));
  }
  return out;
}

export async function logWork(db: Db, args: Json, client: string) {
  return await rpc(db, "log_work", {
    p_project: str(args.project, 120), p_entries: Array.isArray(args.entries) ? args.entries : [],
    p_repo: str(args.repo), p_folder: str(args.folder), p_git: args.git ?? null, p_session: str(args.session, 100),
    p_client: client,
  });
}

// End of a working session, in one call: the handoff, the last log entries, and any memories.
// The parts are independent: a memory that fails validation doesn't lose the handoff.
export async function saveSession(db: Db, args: Json, client: string): Promise<{ out: Json; proposed?: ProposeOutcome }> {
  const out: Json = {};
  const where = { p_repo: str(args.repo), p_folder: str(args.folder), p_git: args.git ?? null, p_session: str(args.session, 100), p_client: client };
  let projectName = str(args.project, 120);
  if (Array.isArray(args.log) && args.log.length) {
    out.log = await rpc(db, "log_work", { p_project: projectName, p_entries: args.log, ...where });
    projectName ??= (out.log as Json & { project?: { name?: string } }).project?.name ?? null;
  }
  if (args.handoff && typeof args.handoff === "object") {
    out.handoff = await rpc(db, "save_handoff", { p_project: projectName, p_handoff: args.handoff, ...where });
    projectName ??= (out.handoff as Json & { project?: { name?: string } }).project?.name ?? null;
  }
  let proposed: ProposeOutcome | undefined;
  const mem = args.memories as Json | undefined;
  if (mem && typeof mem === "object" && Array.isArray(mem.ops) && mem.ops.length) {
    // tag every memory with the project unless the agent already chose projects for it
    const ops = (mem.ops as Json[]).map((o) => (projectName && !Array.isArray(o.projects) ? { ...o, projects: [projectName] } : o));
    proposed = await proposeMemories(db, mem.source ?? {}, ops, client);
    out.memories = proposed.ok ? { ...proposed.result, note: proposed.note } : { rejected: proposed.message };
  }
  if (!Object.keys(out).length) throw new Error("nothing to save: pass handoff, log or memories");
  return { out, proposed };
}

// ---------------------------------------------------------------------------
// The project as a readable document, in the shape of a product context file. Generated from
// Brainch, which stays the source of truth: agents write it into the repo, nobody edits it there.
// ---------------------------------------------------------------------------

const cell = (s: unknown) => String(s ?? "").replace(/\|/g, "\\|").replace(/\s+/g, " ").trim();

export function renderProjectDoc(r: Json, today: string): string {
  // deno-lint-ignore no-explicit-any
  const b = (r.board ?? {}) as any;
  const p = (b.project ?? {}) as Json;
  const h = r.handoff as Json | null;
  const lines: string[] = [];
  const list = (items: Json[] | undefined, fmt: (i: Json) => string) => {
    if (!items?.length) lines.push("Nothing yet.");
    else for (const i of items) lines.push(`- ${fmt(i)}`);
    lines.push("");
  };
  const why = (i: Json) => (i.reason ? ` (${cell(i.reason)})` : "");
  const aging = (i: Json) => (i.aging ? " **Aging: still true?**" : "");

  lines.push(`# ${p.name ?? "Project"} context`, "");
  lines.push(`Generated by Brainch on ${today}. Brainch is the source of truth: change it by telling an agent or in the app, not by editing this file, which is rewritten.`, "");
  if (p.pinned_brief) lines.push(String(p.pinned_brief), "");
  if (h) {
    lines.push("## Where things stand", "");
    if (h.goal) lines.push(`**Goal:** ${h.goal}`, "");
    if (h.state) lines.push(String(h.state), "");
    if (h.next) lines.push(`**Next:** ${h.next}`, "");
    const open = (h.open as string[] | undefined) ?? [];
    if (open.length) {
      lines.push("**Open in this session:**");
      for (const o of open) lines.push(`- ${o}`);
      lines.push("");
    }
    const g = h.git as Json | null;
    if (g) lines.push(`Code: ${[g.repo, g.branch && `branch \`${g.branch}\``, g.commit && `at \`${g.commit}\``].filter(Boolean).join(", ")}`, "");
  }
  if (b.context?.length) {
    lines.push("## Goals and constraints", "");
    list(b.context, (i) => `**${cell(i.status)}:** ${cell(i.text)}${aging(i)}`);
  }
  lines.push("## Decided", "");
  list(b.decided, (i) => `${cell(i.text)}${why(i)}`);
  lines.push("## Hypotheses", "");
  list(b.hypotheses, (i) => `${cell(i.text)}${why(i)}${aging(i)}`);
  lines.push("## Open questions", "");
  list(b.open, (i) => `${cell(i.text)}${aging(i)}`);
  lines.push("## Next", "");
  list(b.next, (i) => `${cell(i.text)}${aging(i)}`);
  lines.push("## Not now", "");
  if (!b.not_now?.length) lines.push("Nothing yet.", "");
  else {
    lines.push("| Item | Why |", "| --- | --- |");
    for (const i of b.not_now) lines.push(`| ${cell(i.text)} | ${cell(i.reason) || "No reason recorded."} |`);
    lines.push("");
  }
  lines.push("## Decision log", "");
  if (!b.decision_log?.length) lines.push("Nothing yet.", "");
  else {
    const label: Record<string, string> = {
      decided: "Decided", hypothesis: "Hypothesis", open_question: "Open", not_now: "Not now", next_step: "Next",
    };
    lines.push("| Date | Change | Reason |", "| --- | --- | --- |");
    for (const e of b.decision_log) {
      const status = label[String(e.status)] ?? e.status;
      const what = e.change === "moved" ? `${label[String(e.from)] ?? e.from} → ${status}: ${e.text}`
        : e.change === "dropped" ? `Dropped (${status}): ${e.text}`
        : e.change === "revised" ? `Revised (${status}): ${e.text}` : `${status}: ${e.text}`;
      lines.push(`| ${e.on} | ${cell(what)} | ${cell(e.reason)} |`);
    }
    lines.push("");
  }
  return lines.join("\n").trimEnd() + "\n";
}

export async function projectDoc(db: Db, args: Json) {
  const r = await rpc(db, "resume_project", { p_project: str(args.project, 120), p_repo: str(args.repo), p_folder: str(args.folder), p_log_limit: 1 });
  if (!r?.found) return r;
  const id = r.board?.project?.id;
  if (id) r.board = await rpc(db, "project_board", { p_project: id, p_log_limit: 200 });
  return { project: r.board?.project, markdown: renderProjectDoc(r, new Date().toISOString().slice(0, 10)) };
}
