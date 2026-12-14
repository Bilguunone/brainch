// Runs the chat model's tool calls against the same memory operations the MCP server uses, with
// the agent session (x-brainch-agent: chat), so the agent ceiling, Inbox routing and Auto-add all
// apply exactly as they do for Claude or ChatGPT.

import {
  AuthError, claimHistory, getEntity, type Json, logRead, openQuestions, proposeMemories, searchMemories,
} from "../_shared/memory.ts";
import { enrichLater } from "../_shared/enrich.ts";
import { resume, whatChanged } from "../_shared/projects.ts";
import { isSensitivity, type Sensitivity, stricter } from "./attachments.ts";
import { CHAT_CLIENT } from "./prompt.ts";
import { candidatesFrom, type Ids } from "./references.ts";

// deno-lint-ignore no-explicit-any
type Db = any;

export type SourceText = { body: string; title: string | null; kind: string; floor: Sensitivity };

export type ToolContext = {
  agentDb: Db;
  // The text a memory may come from: "message" (the user's latest message) or an attachment id.
  source: (from: string) => Promise<SourceText | null>;
  // Records what the model says it used; returns the text the model reads back.
  cite: (input: Record<string, unknown>) => Promise<string>;
  // Set on a regenerated reply whose earlier attempt already proposed memories: no second write.
  savesBlocked?: string | null;
  // Service role, only to write derived "affects" tags on memories this turn saved.
  adminDb?: Db;
};

export type ToolOutcome = { content: string; isError: boolean; memories?: Json; candidates?: Ids };

const CONFIDENCE = ["uncertain", "inferred", "confirmed"];

function ok(payload: unknown): ToolOutcome {
  return { content: typeof payload === "string" ? payload : JSON.stringify(payload), isError: false };
}
function fail(message: string): ToolOutcome {
  return { content: message, isError: true };
}
function read(ctx: ToolContext, tool: string, input: Record<string, unknown>, payload: unknown): ToolOutcome {
  const candidates = candidatesFrom(tool, input, payload);
  logRead(ctx.agentDb, tool, candidates);
  return { ...ok(payload), candidates };
}

// Builds the propose source from server-held text. The model never supplies the body itself, so a
// quote can only ground in words the user actually sent or attached.
export function buildSource(src: SourceText, input: Record<string, unknown>): Json | string {
  if (!CONFIDENCE.includes(String(input.confidence))) return "confidence must be uncertain, inferred or confirmed";
  if (!isSensitivity(input.sensitivity)) return "sensitivity must be normal, private, financial, health or intimate";
  const title = typeof input.title === "string" && input.title.trim() ? input.title.trim().slice(0, 200) : src.title;
  return {
    body: src.body,
    title,
    kind: src.kind,
    confidence: input.confidence,
    // never less private than the attachment's own Shared/Private marker
    sensitivity: stricter(input.sensitivity, src.floor),
  };
}

export async function runTool(ctx: ToolContext, name: string, input: Record<string, unknown>): Promise<ToolOutcome> {
  try {
    switch (name) {
      case "search_memories":
        if (typeof input.query !== "string" || !input.query.trim()) return fail("query is required");
        return read(ctx, name, input, await searchMemories(ctx.agentDb, input as { query: string }));
      case "get_entity":
        if (typeof input.ref !== "string" || !input.ref.trim()) return fail("ref is required");
        return read(ctx, name, input, await getEntity(ctx.agentDb, input.ref, input.depth ?? "brief"));
      case "memory_history":
        if (typeof input.claim_id !== "string") return fail("claim_id is required");
        return read(ctx, name, input, await claimHistory(ctx.agentDb, input.claim_id));
      case "open_questions":
        return read(ctx, name, input, await openQuestions(ctx.agentDb, input.limit ?? 10));
      case "what_changed":
        return read(ctx, name, input, await whatChanged(ctx.agentDb, input));
      case "project_status":
        return read(ctx, name, input, await resume(ctx.agentDb, input));
      case "cite":
        return ok(await ctx.cite(input));
      case "save_memories": {
        if (ctx.savesBlocked) return fail(ctx.savesBlocked);
        if (typeof input.from !== "string") return fail("from is required: \"message\" or an attachment id");
        if (!Array.isArray(input.ops) || input.ops.length === 0) return fail("ops must be a non-empty list");
        if (input.ops.length > 20) return fail("at most 20 ops per call");
        const src = await ctx.source(input.from);
        if (!src) return fail(`Unknown source "${input.from}". Use "message" or the id of an attachment in this conversation.`);
        const source = buildSource(src, input);
        if (typeof source === "string") return fail(source);
        const out = await proposeMemories(ctx.agentDb, source, input.ops, CHAT_CLIENT);
        if (!out.ok) return fail(`Rejected, nothing was saved: ${out.message}`);
        enrichLater(ctx.agentDb, ctx.adminDb, out.claimIds);
        return { ...ok({ ...out.result, note: out.note }), memories: out.result };
      }
      default:
        return fail(`Unknown tool: ${name}`);
    }
  } catch (e) {
    if (e instanceof AuthError) throw e;
    return fail(`Error: ${(e as Error)?.message ?? String(e)}`);
  }
}
