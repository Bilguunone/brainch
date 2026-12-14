// Composer attachments: what the app may send, how each becomes text the model reads, and how
// each becomes the source of a memory proposed from it. Pure functions, so they're unit tested.

export const SENSITIVITIES = ["normal", "private", "financial", "health", "intimate"] as const;
export type Sensitivity = typeof SENSITIVITIES[number];

const RANK: Record<Sensitivity, number> = { normal: 0, private: 1, financial: 2, health: 2, intimate: 3 };

export function isSensitivity(s: unknown): s is Sensitivity {
  return typeof s === "string" && (SENSITIVITIES as readonly string[]).includes(s);
}

// The stricter of two sensitivities. Two different tiers of the same rank (health vs financial)
// can't be ordered, so protect above both, as the engine does for a source holding both.
export function stricter(a: Sensitivity, b: Sensitivity): Sensitivity {
  if (a === b) return a;
  if (RANK[a] === RANK[b]) return "intimate";
  return RANK[a] > RANK[b] ? a : b;
}

// The strictest of a list of sensitivities from the database. Anything unrecognised counts as
// intimate, so a surprise can only make a save more private.
export function strictestOf(list: unknown): Sensitivity {
  if (!Array.isArray(list)) return "normal";
  return list.reduce<Sensitivity>((f, s: unknown) => stricter(f, isSensitivity(s) ? s : "intimate"), "normal");
}

export const LIMITS = {
  attachments: 8,
  summary: 4_000,
  text: 50_000, // full text, only when the user chose to send it instead of the summary
  title: 200,
  message: 8_000,
};

export type AppAttachment =
  | { type: "memory" | "topic" | "source"; id: string }
  | { type: "link"; url: string; title?: string; summary: string; text?: string; private?: boolean }
  | { type: "file" | "photo"; title?: string; summary: string; text?: string; private?: boolean }
  | { type: "connector"; provider: string; title?: string; url?: string; summary: string; text?: string; private?: boolean };

// One attachment, resolved and ready to store in chat_attachments.
export type ResolvedAttachment = {
  type: AppAttachment["type"];
  ref_id: string | null;
  title: string | null;
  url: string | null;
  provider: string | null;
  summary: string;
  body: string; // what the model reads and what a memory may quote
  sensitivity: Sensitivity;
  source_kind: "chat" | "file" | "url" | "import" | "voice" | "typed"; // sources.kind for memories from it
};

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export class InputError extends Error {
  constructor(public code: string, message: string) {
    super(message);
  }
}

function str(v: unknown, field: string, max: number, required: boolean): string | undefined {
  if (v === undefined || v === null || v === "") {
    if (required) throw new InputError("bad_attachment", `${field} is required`);
    return undefined;
  }
  if (typeof v !== "string") throw new InputError("bad_attachment", `${field} must be text`);
  const t = v.trim();
  if (required && !t) throw new InputError("bad_attachment", `${field} is required`);
  if (t.length > max) throw new InputError("attachment_too_long", `${field} is longer than ${max} characters`);
  return t || undefined;
}

// Validates the shape of what the app sent. Lookups (memory, topic, source) happen later.
export function parseAttachments(raw: unknown): AppAttachment[] {
  if (raw === undefined || raw === null) return [];
  if (!Array.isArray(raw)) throw new InputError("bad_attachment", "attachments must be a list");
  if (raw.length > LIMITS.attachments) {
    throw new InputError("too_many_attachments", `at most ${LIMITS.attachments} attachments per message`);
  }
  return raw.map((a, i) => {
    if (!a || typeof a !== "object") throw new InputError("bad_attachment", `attachment ${i + 1} must be an object`);
    const o = a as Record<string, unknown>;
    const priv = o.private === undefined ? undefined : o.private === true;
    switch (o.type) {
      case "memory":
      case "topic":
      case "source": {
        if (typeof o.id !== "string" || !UUID.test(o.id)) throw new InputError("bad_attachment", `attachment ${i + 1}: id must be a uuid`);
        return { type: o.type, id: o.id };
      }
      case "link": {
        const url = str(o.url, "url", 2_000, true)!;
        if (!/^https?:\/\//i.test(url)) throw new InputError("bad_attachment", `attachment ${i + 1}: url must be http(s)`);
        return {
          type: "link", url, title: str(o.title, "title", LIMITS.title, false),
          summary: str(o.summary, "summary", LIMITS.summary, true)!, text: str(o.text, "text", LIMITS.text, false), private: priv,
        };
      }
      case "file":
      case "photo":
        return {
          type: o.type, title: str(o.title, "title", LIMITS.title, false),
          summary: str(o.summary, "summary", LIMITS.summary, true)!, text: str(o.text, "text", LIMITS.text, false), private: priv,
        };
      case "connector":
        return {
          type: "connector", provider: str(o.provider, "provider", 80, true)!, title: str(o.title, "title", LIMITS.title, false),
          url: str(o.url, "url", 2_000, false), summary: str(o.summary, "summary", LIMITS.summary, true)!,
          text: str(o.text, "text", LIMITS.text, false), private: priv,
        };
      default:
        throw new InputError("bad_attachment", `attachment ${i + 1}: unknown type ${JSON.stringify(o.type)}`);
    }
  });
}

// Attachments the app describes itself (link, file, photo, connector). The summary is the default;
// full text only goes to the model when the app sent `text`.
export function resolveAppSupplied(a: Exclude<AppAttachment, { id: string }>): ResolvedAttachment {
  const sensitivity: Sensitivity = a.private ? "private" : "normal";
  const base = { ref_id: null, summary: a.summary, body: a.text ?? a.summary, sensitivity };
  switch (a.type) {
    case "link":
      return { ...base, type: "link", title: a.title ?? null, url: a.url, provider: null, source_kind: "url" };
    case "connector":
      return { ...base, type: "connector", title: a.title ?? null, url: a.url ?? null, provider: a.provider, source_kind: "import" };
    default:
      return { ...base, type: a.type, title: a.title ?? null, url: null, provider: null, source_kind: "file" };
  }
}

function clip(s: string, max: number) {
  return s.length <= max ? s : s.slice(0, max - 1) + "…";
}

// A single memory the user @-mentioned. Resolved with the user's own session, so a Private memory
// comes along when the user picks it; its sensitivity carries over to anything saved from it.
type Named = { name?: string | null };
export function resolveMemory(row: { id: string; text: string; sensitivity: string; entity?: Named | Named[] | null }): ResolvedAttachment {
  const sensitivity = isSensitivity(row.sensitivity) ? row.sensitivity : "intimate";
  const entity = Array.isArray(row.entity) ? row.entity[0] : row.entity;
  const name = entity?.name?.trim() || undefined;
  const text = name ? `${name}: ${row.text}` : row.text;
  return {
    type: "memory", ref_id: row.id, title: name ?? null, url: null, provider: null,
    summary: clip(text, LIMITS.summary), body: text, sensitivity, source_kind: "chat",
  };
}

// A topic (entity) the user @-mentioned: its brief, read through the chat agent's session.
// sensitivity is the strictest of the topic and the memories its brief shows.
export function resolveTopic(id: string, brief: unknown, sensitivity: Sensitivity = "normal"): ResolvedAttachment {
  const b = (brief ?? {}) as Record<string, unknown>;
  const name = typeof b.name === "string" ? b.name : null;
  const text = clip(typeof brief === "string" ? brief : JSON.stringify(brief), LIMITS.text);
  return {
    type: "topic", ref_id: id, title: name, url: null, provider: null,
    summary: clip(text, LIMITS.summary), body: text, sensitivity, source_kind: "chat",
  };
}

// An existing Brainch source (a recent capture, import or connector item).
export function resolveSource(row: { id: string; title: string | null; body: string; kind: string; sensitivity: string }): ResolvedAttachment {
  const sensitivity = isSensitivity(row.sensitivity) ? row.sensitivity : "intimate";
  const kind = (["chat", "file", "url", "import", "voice", "typed"] as const).find((k) => k === row.kind) ?? "import";
  const body = clip(row.body, LIMITS.text);
  return {
    type: "source", ref_id: row.id, title: row.title, url: null, provider: null,
    summary: clip(row.title ? `${row.title}\n${row.body}` : row.body, LIMITS.summary), body, sensitivity, source_kind: kind,
  };
}

function escapeAttr(s: string) {
  return s.replace(/&/g, "&amp;").replace(/"/g, "&quot;").replace(/</g, "&lt;");
}

// The text block the model reads for one stored attachment. Everything here is stored with the
// message and replayed byte for byte on later turns.
export function attachmentBlock(id: string, a: ResolvedAttachment): string {
  const attrs = [
    `id="${id}"`,
    `type="${a.type}"`,
    a.title ? `title="${escapeAttr(a.title)}"` : null,
    a.provider ? `provider="${escapeAttr(a.provider)}"` : null,
    a.url ? `url="${escapeAttr(a.url)}"` : null,
    `visibility="${a.sensitivity === "normal" ? "shared" : "private"}"`,
    a.body === a.summary ? `content="summary"` : `content="full"`,
  ].filter(Boolean).join(" ");
  return `<attachment ${attrs}>\n${a.body.replace(/<\/attachment>/gi, "</ attachment>")}\n</attachment>`;
}
