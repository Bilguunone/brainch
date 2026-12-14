// Unit tests for citations, actions, request-id replay and the fixtures in docs/fixtures/chat.
// Run: deno test supabase/functions/chat/

import { assert, assertEquals, assertThrows } from "jsr:@std/assert@1";
import {
  addCitations, buildActions, candidatesFrom, emptyIds, emptyRefs, memoriesEvent, mergeIds, pendingCount, requestedCitations,
} from "./references.ts";
import { parseSse, replayEvents } from "./replay.ts";
import { canRegenerate, parseRequest, planSeen, RequestError, savesBlockedNote } from "./request.ts";

const FIX = new URL("../../../docs/fixtures/chat/", import.meta.url);
const id = (n: number) => `00000000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const WREN = id(1), KESTREL = id(2), OTHER = id(3);
const C1 = id(11), C2 = id(12), C3 = id(13), PRIVATE = id(14);

// ----- candidates ----------------------------------------------------------

Deno.test("candidates come only from what a tool returned", () => {
  const search = candidatesFrom("search_memories", { query: "x" }, {
    results: [{ claim_id: C1, entity_id: WREN, text: "Wren builds Kestrel" }, { claim_id: "not-an-id", entity_id: null }],
  });
  assertEquals(search, { claims: [C1], entities: [WREN] });

  const entity = candidatesFrom("get_entity", { ref: "Wren" }, {
    found: true, entity: { id: WREN }, claims: [{ id: C1 }, { id: C2 }], children: [{ id: KESTREL }],
  });
  assertEquals(entity, { claims: [C1, C2], entities: [WREN, KESTREL] });

  assertEquals(candidatesFrom("get_entity", {}, { found: false }), emptyIds());
  assertEquals(candidatesFrom("save_memories", {}, { claims: [{ id: C3 }] }), emptyIds(), "a save is not evidence");
  assertEquals(candidatesFrom("search_memories", {}, "Error: boom"), emptyIds());
});

Deno.test("mergeIds dedupes and lowercases", () => {
  const ids = mergeIds(emptyIds(), { claims: [C1, C1.toUpperCase()], entities: [WREN] });
  assertEquals(ids, { claims: [C1], entities: [WREN] });
});

// ----- citations ------------------------------------------------------------

Deno.test("only candidates can be cited, in the model's order", () => {
  const candidates = { claims: [C1, C2], entities: [WREN, KESTREL] };
  const want = requestedCitations({ claim_ids: [C2, C3, C1, C2], entity_ids: [OTHER, KESTREL] }, candidates);
  assertEquals(want.claims, [C2, C1], "C3 was never shown to the model");
  assertEquals(want.entities, [KESTREL]);
  assertEquals(want.rejected, 3); // C3, duplicate C2, OTHER
});

Deno.test("nothing is inferred: no cite call means no references", () => {
  assertEquals(requestedCitations({}, { claims: [C1], entities: [WREN] }), { claims: [], entities: [], rejected: 0 });
  assertEquals(requestedCitations({ claim_ids: "C1" }, { claims: [C1], entities: [] }).claims, []);
});

Deno.test("snapshots are cumulative and add only readable entities", () => {
  const refs = emptyRefs();
  addCitations(refs, [{ id: C1, entity_id: WREN }], [], new Set([WREN]));
  addCitations(refs, [{ id: C2, entity_id: KESTREL }, { id: C1, entity_id: WREN }], [KESTREL], new Set([WREN, KESTREL]));
  assertEquals(refs.claims.map((c) => c.id), [C1, C2]);
  assertEquals(refs.entities.map((e) => e.id), [WREN, KESTREL]);

  // a private attached memory: the claim is cited, its unreadable entity is not added
  addCitations(refs, [{ id: PRIVATE, entity_id: OTHER }], [], new Set());
  assertEquals(refs.claims.at(-1), { id: PRIVATE, entity_id: OTHER });
  assert(!refs.entities.some((e) => e.id === OTHER));
});

// ----- actions --------------------------------------------------------------

Deno.test("actions are allowlisted and validated", () => {
  const refs = { entities: [{ id: KESTREL }], claims: [] };
  const names = new Map([[KESTREL, "Kestrel"], [WREN, "Wren"]]);
  assertEquals(buildActions([KESTREL, WREN, OTHER], refs, names, 0), [
    { type: "open_topic", entity_id: KESTREL, label: "Explore Kestrel" },
  ], "Wren wasn't cited, OTHER isn't readable");
  assertEquals(buildActions([], refs, names, 2), [{ type: "review_inbox", label: "Review memories" }]);
  assertEquals(buildActions([], refs, names, 0), [], "nothing waiting, no Inbox action");
  const many = { entities: [{ id: WREN }, { id: KESTREL }, { id: OTHER }], claims: [] };
  const all = new Map([[WREN, "Wren"], [KESTREL, "Kestrel"], [OTHER, "A very long project name that keeps going on"]]);
  const acts = buildActions([OTHER, WREN, KESTREL], many, all, 0);
  assertEquals(acts.length, 2, "at most two topics");
  assert(acts[0].label.length <= 41);
});

Deno.test("memories events keep only the documented fields", () => {
  const ev = memoriesEvent({
    source_id: id(20), routed: "mixed", internal: "x",
    claims: [{ id: C1, op: "assert", predicate: "note", text: "t", status: "active", quote: "q", embedding: [1] },
      { id: C2, op: "assert", predicate: "note", text: "u", status: "weird" }],
  });
  assertEquals(ev, {
    source_id: id(20), routed: "mixed",
    claims: [{ id: C1, op: "assert", predicate: "note", text: "t", status: "active" },
      { id: C2, op: "assert", predicate: "note", text: "u", status: "pending" }],
  });
  assertEquals(pendingCount([ev]), 1);
});

// ----- requests: duplicate sends, lost streams, regenerate ------------------

Deno.test("old clients: no request id, no regenerate", () => {
  const r = parseRequest({ message: " hi " }, 8000);
  assertEquals(r, { message: "hi", conversationId: null, requestId: null, regenerate: null });
});

Deno.test("request validation", () => {
  assertThrows(() => parseRequest({ message: "hi", request_id: "nope" }, 8000), RequestError);
  assertThrows(() => parseRequest({ regenerate: id(1) }, 8000), RequestError, "needs conversation_id");
  assertThrows(() => parseRequest({ regenerate: id(1), conversation_id: id(2), message: "x" }, 8000), RequestError);
  assertEquals(parseRequest({ regenerate: id(1), conversation_id: id(2) }, 8000).regenerate, id(1));
});

Deno.test("a repeated request id never answers twice", () => {
  assertEquals(planSeen({ conversationMatches: true, hasReply: true, busy: false }), "replay", "lost done: replay");
  assertEquals(planSeen({ conversationMatches: true, hasReply: true, busy: true }), "replay");
  assertEquals(planSeen({ conversationMatches: true, hasReply: false, busy: true }), "in_progress", "duplicate send while answering");
  assertEquals(planSeen({ conversationMatches: true, hasReply: false, busy: false }), "resume", "function died before the reply");
  assertEquals(planSeen({ conversationMatches: false, hasReply: true, busy: false }), "conflict");
});

Deno.test("regenerate only the latest message; saves blocked after the first", () => {
  assert(canRegenerate(41, 41));
  assert(!canRegenerate(39, 41));
  assert(!canRegenerate(41, null));
  assertEquals(savesBlockedNote(0), null);
  assert(savesBlockedNote(1)!.includes("already saved"));
});

// ----- fixtures -------------------------------------------------------------

const EVENTS = new Set(["start", "text", "tool", "memories", "references", "actions", "error", "done"]);

async function fixture(name: string) {
  return parseSse(await Deno.readTextFile(new URL(name, FIX)));
}

for (const name of ["cited.sse", "uncited.sse", "mixed_writes.sse", "private_attachment.sse", "stopped.sse", "legacy.sse", "regenerate.sse", "regenerate_failed.sse", "replay.sse", "timeout.sse"]) {
  Deno.test(`fixture ${name} follows the contract`, async () => {
    const events = await fixture(name);
    assertEquals(events[0][0], "start");
    assertEquals(events.at(-1)![0], "done");
    for (const [n, d] of events) {
      assert(EVENTS.has(n), `unknown event ${n}`);
      if (n === "references") {
        const r = d as { entities: unknown[]; claims: { id: string; entity_id: string }[] };
        assert(Array.isArray(r.entities) && Array.isArray(r.claims));
        for (const c of r.claims) assert(c.id && c.entity_id);
      }
      if (n === "actions") {
        for (const a of (d as { actions: { type: string }[] }).actions) assert(["open_topic", "review_inbox"].includes(a.type));
      }
    }
    // plain text is always the whole answer, whatever the rich events say
    const text = events.filter(([n]) => n === "text").map(([, d]) => (d as { delta: string }).delta).join("");
    const status = (events.at(-1)![1] as { status: string }).status;
    assert(text.length > 0 || status !== "complete", "a complete answer always has plain text");
    // the last references and actions come before done
    const names = events.map(([n]) => n);
    assert(names.lastIndexOf("references") < names.indexOf("done"));
    assert(names.lastIndexOf("actions") < names.indexOf("done"));
  });
}

Deno.test("replaying the stored history row gives replay.sse", async () => {
  const history = JSON.parse(await Deno.readTextFile(new URL("history.json", FIX)));
  const [user, reply] = history;
  const live = await fixture("cited.sse");
  const done = live.at(-1)![1] as { usage: unknown };
  const out = replayEvents(
    { id: "0d0a3c1e-5b7a-4f43-9a51-6f0c2b1e9a01", title: "What is Wren building?" },
    user,
    { ...reply, usage: done.usage },
    reply.references,
    reply.actions,
  );
  assertEquals(out, await fixture("replay.sse"));
  // the same answer text as the live stream
  const text = (evs: [string, unknown][]) => evs.filter(([n]) => n === "text").map(([, d]) => (d as { delta: string }).delta).join("");
  assertEquals(text(out), text(live));
});

Deno.test("history rows carry no transcript, tool output or reasoning", async () => {
  const history = JSON.parse(await Deno.readTextFile(new URL("history.json", FIX)));
  for (const row of history) {
    for (const k of ["api_json", "retrieved", "wrote", "thinking"]) assert(!(k in row), `${k} must not be in history`);
  }
});

Deno.test("fixture details: legacy, private attachment, regenerate", async () => {
  const legacy = await fixture("legacy.sse");
  assertEquals((legacy[0][1] as { request_id: unknown }).request_id, null);
  const priv = await fixture("private_attachment.sse");
  const start = priv[0][1] as { attachments: { ref_id: string; private: boolean }[] };
  const refs = priv.find(([n]) => n === "references")![1] as { entities: unknown[]; claims: { id: string }[] };
  assertEquals(refs.claims.map((c) => c.id), [start.attachments[0].ref_id], "only the selected private memory");
  assertEquals(refs.entities, [], "its entity isn't Shared, so it isn't added");
  const regen = await fixture("regenerate.sse");
  assert((regen[0][1] as { replaces?: string }).replaces);
  const failed = await fixture("regenerate_failed.sse");
  assertEquals((failed.at(-1)![1] as { status: string }).status, "error");
  const mixed = await fixture("mixed_writes.sse");
  const mem = mixed.find(([n]) => n === "memories")![1] as { routed: string; claims: { op: string; status: string }[] };
  assertEquals(mem.routed, "mixed");
  assert(mem.claims.filter((c) => c.op === "retract").every((c) => c.status === "pending"), "deletions wait for review");
});

// ----- confirmations ----------------------------------------------------------

import { confirmationBody, SYSTEM_PROMPT } from "./prompt.ts";
import { ERROR_MESSAGES } from "./replay.ts";

Deno.test("a yes to a proposed memory has quotable words", () => {
  const reply = `Your memories point to Ash. Should I save "Ash is my partner" as a memory?`;
  const body = confirmationBody(reply, "Yeah do that");
  assert(body.includes("Ash is my partner"), "the proposal can be quoted verbatim");
  assert(body.endsWith("The user replied: Yeah do that"));
  assert(body.indexOf("Brainch said:") < body.indexOf("The user replied:"));
  const long = confirmationBody("x".repeat(9000) + " save \"Ash is my partner\"?", "yes");
  assert(long.includes("Ash is my partner"), "a long reply keeps its end, where the proposal is");
});

Deno.test("prompt: confirmations, guesses, relationships and removed attachments", () => {
  for (const s of ['"confirmation"', "guess", "personal relationships are private", 'removed="true"']) {
    assert(SYSTEM_PROMPT.includes(s), s);
  }
  assert(ERROR_MESSAGES.timeout);
});
