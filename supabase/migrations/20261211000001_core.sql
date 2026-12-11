-- Bower memory engine v1: core schema.
-- Design doc: Sources -> Claims -> Entities, append-only, actor provenance on every event.
-- Writes go ONLY through the security-definer functions in 20261211000002_functions.sql.
-- Clients get read access through RLS; they never insert or update tables directly.

create extension if not exists vector with schema extensions;

-- ---------------------------------------------------------------------------
-- Rank helpers (the monotonic safety rules ported from self-atlas)
-- ---------------------------------------------------------------------------

create or replace function public.confidence_rank(c text) returns int
language sql immutable as $$
  select case c when 'uncertain' then 1 when 'inferred' then 2 when 'confirmed' then 3 end
$$;

create or replace function public.sensitivity_rank(s text) returns int
language sql immutable as $$
  select case s when 'normal' then 0 when 'private' then 1
                when 'financial' then 2 when 'health' then 2 when 'intimate' then 3 end
$$;

-- ---------------------------------------------------------------------------
-- 1. sources: raw, immutable, verbatim. Grounding quotes must match body.
-- ---------------------------------------------------------------------------

create table public.sources (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null references auth.users(id) on delete cascade,
  kind        text not null check (kind in ('typed','chat','file','url','voice','import')),
  title       text,
  body        text not null check (length(body) > 0),
  confidence  text not null default 'confirmed'
              check (confidence in ('uncertain','inferred','confirmed')),
  sensitivity text not null default 'normal'
              check (sensitivity in ('normal','private','financial','health','intimate')),
  actor       text not null,            -- 'user' or 'agent:<oauth client_id>'
  client      text,                     -- free label: claude.ai, chatgpt, bower-ios, importer:apple-music
  created_at  timestamptz not null default now()
);
create index sources_owner_created on public.sources (owner_id, created_at desc);

-- ---------------------------------------------------------------------------
-- 2. entities: the graph nodes.
-- ---------------------------------------------------------------------------

create table public.entities (
  id           uuid primary key default gen_random_uuid(),
  owner_id     uuid not null references auth.users(id) on delete cascade,
  kind         text not null check (kind in ('self','person','project','place','org','thing','concept','period')),
  name         text not null check (length(trim(name)) > 0),
  aliases      text[] not null default '{}',
  sensitivity  text not null default 'normal'
               check (sensitivity in ('normal','private','financial','health','intimate')),
  pinned_brief text,                    -- the one paragraph you write yourself (projects)
  merged_into  uuid references public.entities(id),
  created_by   text not null,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);
create index entities_owner_kind on public.entities (owner_id, kind) where merged_into is null;
create index entities_owner_lname on public.entities (owner_id, lower(name)) where merged_into is null;
create unique index entities_one_self on public.entities (owner_id) where kind = 'self';

-- ---------------------------------------------------------------------------
-- 3. predicates: the curated vocabulary. owner_id null = built-in.
-- ---------------------------------------------------------------------------

create table public.predicates (
  key            text primary key check (key ~ '^[a-z][a-z_]*$'),
  owner_id       uuid references auth.users(id) on delete cascade,
  label          text not null,
  subject_kinds  text[] not null,        -- which entity kinds it can describe
  value_type     text not null check (value_type in ('entity','text','date','number','enum')),
  object_kinds   text[],                 -- for value_type = entity
  enum_values    text[],                 -- for value_type = enum
  cardinality    text not null check (cardinality in ('one','many')),
  stale_after    interval,               -- null = never goes stale
  min_sensitivity text not null default 'normal'
                 check (min_sensitivity in ('normal','private','financial','health','intimate')),
  created_at     timestamptz not null default now(),
  check (value_type <> 'entity' or object_kinds is not null),
  check (value_type <> 'enum' or enum_values is not null)
);

-- ---------------------------------------------------------------------------
-- 4. claims: one row per version. Pending rows ARE the Inbox.
-- ---------------------------------------------------------------------------

create table public.claims (
  id              uuid primary key default gen_random_uuid(),
  owner_id        uuid not null references auth.users(id) on delete cascade,
  lineage_id      uuid not null default gen_random_uuid(),   -- shared across a supersede chain
  op              text not null default 'assert' check (op in ('assert','supersede','retract')),
  status          text not null check (status in ('pending','active','superseded','retracted','rejected')),
  target_id       uuid references public.claims(id),         -- for supersede / retract
  entity_id       uuid not null references public.entities(id),
  predicate       text not null references public.predicates(key),
  value_entity_id uuid references public.entities(id),
  value_text      text,
  value_date      date,
  value_num       numeric,
  value_unit      text,
  value_enum      text,
  text            text not null check (length(trim(text)) > 0),  -- the readable statement
  confidence      text not null check (confidence in ('uncertain','inferred','confirmed')),
  sensitivity     text not null check (sensitivity in ('normal','private','financial','health','intimate')),
  valid_from      date,
  valid_to        date,
  source_id       uuid not null references public.sources(id),
  quote           text not null check (length(quote) > 0),
  actor           text not null,
  client          text,
  embedding       extensions.vector(384),
  fts             tsvector generated always as (
                    to_tsvector('simple', text || ' ' || coalesce(value_text, '') || ' ' || coalesce(value_enum, ''))
                  ) stored,
  created_at      timestamptz not null default now(),
  decided_at      timestamptz,
  check (valid_to is null or valid_from is null or valid_to >= valid_from),
  check (op = 'assert' or target_id is not null),
  check (num_nonnulls(value_entity_id, value_text, value_date, value_num, value_enum) <= 1)
);
create index claims_active_slot on public.claims (owner_id, entity_id, predicate) where status = 'active';
create index claims_pending on public.claims (owner_id, source_id, created_at) where status = 'pending';
create index claims_value_entity on public.claims (value_entity_id) where status = 'active';
create index claims_lineage on public.claims (lineage_id);
create index claims_fts on public.claims using gin (fts);
create index claims_embedding on public.claims using hnsw (embedding extensions.vector_cosine_ops);

-- ---------------------------------------------------------------------------
-- 5. claim_contexts: claims tagged to projects, many-to-many.
-- ---------------------------------------------------------------------------

create table public.claim_contexts (
  claim_id   uuid not null references public.claims(id) on delete cascade,
  project_id uuid not null references public.entities(id) on delete cascade,
  owner_id   uuid not null references auth.users(id) on delete cascade,
  added_by   text not null,
  at         timestamptz not null default now(),
  primary key (claim_id, project_id)
);
create index claim_contexts_project on public.claim_contexts (project_id);

-- ---------------------------------------------------------------------------
-- 6. events: append-only log. Drives Inbox diffs, undo and "what did I believe in March".
-- ---------------------------------------------------------------------------

create table public.events (
  id        bigint generated always as identity primary key,
  owner_id  uuid not null references auth.users(id) on delete cascade,
  at        timestamptz not null default now(),
  actor     text not null,
  client    text,
  op        text not null check (op in ('propose','accept','reject','supersede','retract','tag','create_entity','merge')),
  claim_id  uuid references public.claims(id),
  entity_id uuid references public.entities(id),
  source_id uuid references public.sources(id),
  reason    text,
  data      jsonb
);
create index events_claim on public.events (claim_id, at);
create index events_owner_at on public.events (owner_id, at desc);

-- ---------------------------------------------------------------------------
-- 7. summaries: derived cache, never the source of truth.
-- ---------------------------------------------------------------------------

create table public.summaries (
  entity_id   uuid not null references public.entities(id) on delete cascade,
  owner_id    uuid not null references auth.users(id) on delete cascade,
  tier        text not null check (tier in ('brief')),          -- 'line' is a live template, never stored
  scope       text not null default 'normal' check (scope in ('normal')),  -- v1: normal claims only
  body        text not null,
  cites       uuid[] not null,                                   -- every sentence must cite claim ids
  generated_by text not null,                                    -- e.g. 'device:foundation-models'
  generated_at timestamptz not null default now(),
  stale_since timestamptz,
  primary key (entity_id, tier, scope)
);

-- ---------------------------------------------------------------------------
-- Row level security: read your own rows; no direct writes.
-- ---------------------------------------------------------------------------

alter table public.sources        enable row level security;
alter table public.entities       enable row level security;
alter table public.predicates     enable row level security;
alter table public.claims         enable row level security;
alter table public.claim_contexts enable row level security;
alter table public.events         enable row level security;
alter table public.summaries      enable row level security;

create policy own_read on public.sources        for select to authenticated using (owner_id = auth.uid());
create policy own_read on public.entities       for select to authenticated using (owner_id = auth.uid());
create policy own_read on public.claims         for select to authenticated using (owner_id = auth.uid());
create policy own_read on public.claim_contexts for select to authenticated using (owner_id = auth.uid());
create policy own_read on public.events         for select to authenticated using (owner_id = auth.uid());
create policy own_read on public.summaries      for select to authenticated using (owner_id = auth.uid());
create policy vocab_read on public.predicates   for select to authenticated using (owner_id is null or owner_id = auth.uid());

-- Agents (OAuth client tokens) must not read sensitive rows straight off PostgREST either.
create or replace function public.caller_is_agent() returns boolean
language sql stable as $$ select coalesce(auth.jwt() ->> 'client_id', '') <> '' $$;

create policy agent_ceiling on public.claims as restrictive for select to authenticated
  using (not public.caller_is_agent() or sensitivity = 'normal');
create policy agent_ceiling on public.sources as restrictive for select to authenticated
  using (not public.caller_is_agent() or sensitivity = 'normal');
create policy agent_ceiling on public.entities as restrictive for select to authenticated
  using (not public.caller_is_agent() or sensitivity = 'normal');

create policy agent_ceiling on public.events as restrictive for select to authenticated
  using (not public.caller_is_agent()
         or (claim_id is not null and exists (select 1 from public.claims c where c.id = events.claim_id)));

revoke insert, update, delete on all tables in schema public from anon, authenticated;
