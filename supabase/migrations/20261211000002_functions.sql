-- Bower memory engine v1: the write path (propose / review) and the read path
-- (search_claims / get_entity / claim_history). Every MCP read is ONE call to one of these.

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- Who is calling. OAuth client tokens carry a client_id claim; the app's own session doesn't.
create or replace function public.current_actor() returns text
language sql stable as $$
  select case when public.caller_is_agent() then 'agent:' || (auth.jwt() ->> 'client_id') else 'user' end
$$;

-- Unicode-safe word tokens (Latin + Cyrillic), at least 3 chars, minus a few stopwords.
create or replace function public.word_tokens(t text) returns text[]
language sql immutable as $$
  select coalesce(array_agg(distinct w), '{}')
  from regexp_split_to_table(lower(normalize(coalesce(t, ''), NFKC)),
         '[\s\.,;:!\?"''`\(\)\[\]\{\}<>/\\|\-–—…«»“”‘’*_#@~+=&%$^]+') as w
  where length(w) >= 3
    and w not in ('the','and','was','for','that','with','this','have','has','from','are','but',
                  'not','you','his','her','they','she','him','its','our','their','been','were',
                  'will','would','about','into','than','then','just','also','very')
$$;

-- self-atlas's grounding guardrail: claim text must share a real word with its quote.
create or replace function public.has_lexical_anchor(claim_text text, quote text) returns boolean
language sql immutable as $$
  select public.word_tokens(claim_text) && public.word_tokens(quote)
$$;

-- Read-side currency: an accepted version whose validity window covers today.
-- A version superseded by a FUTURE-dated correction stays current until that correction starts.
create or replace function public.is_current(c public.claims) returns boolean
language sql stable as $$
  select c.status in ('active','superseded','retracted') and c.op <> 'retract' and c.decided_at is not null
     and (c.valid_from is null or c.valid_from <= current_date)
     and (c.valid_to   is null or c.valid_to   >  current_date)
$$;

create or replace function public.ensure_self(p_owner uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  select id into v_id from entities where owner_id = p_owner and kind = 'self';
  if v_id is null then
    insert into entities (owner_id, kind, name, aliases, created_by)
    values (p_owner, 'self', 'me', array['I','myself'], 'system')
    returning id into v_id;
  end if;
  return v_id;
end $$;

-- Resolve an entity reference: "Ari", {"name":"Ari","kind":"person"} or {"id":"..."}.
-- Exact name/alias only. A nickname never silently merges two people (self-atlas rule).
create or replace function public.resolve_entity(
  p_owner uuid, p_ref jsonb, p_actor text, p_client text, p_allow_create boolean default true,
  p_sensitivity text default 'normal'
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_name text; v_kind text; v_id uuid; v_count int;
begin
  if p_ref is null or p_ref = 'null'::jsonb then
    raise exception 'entity reference missing';
  end if;
  if jsonb_typeof(p_ref) = 'string' then
    v_name := p_ref #>> '{}';
  else
    if p_ref ? 'id' then
      select id into v_id from entities
       where id = (p_ref->>'id')::uuid and owner_id = p_owner and merged_into is null;
      if v_id is null then raise exception 'entity % not found', p_ref->>'id'; end if;
      return v_id;
    end if;
    v_name := p_ref->>'name';
    v_kind := p_ref->>'kind';
  end if;
  v_name := trim(coalesce(v_name, ''));
  if v_name = '' then raise exception 'entity reference needs a name or id'; end if;

  if lower(v_name) in ('me','i','myself','self') and coalesce(v_kind, 'self') = 'self' then
    return public.ensure_self(p_owner);
  end if;

  select count(*), min(id::text)::uuid into v_count, v_id
    from entities e
   where e.owner_id = p_owner and e.merged_into is null
     and (v_kind is null or e.kind = v_kind)
     and (lower(e.name) = lower(v_name)
          or lower(v_name) = any (select lower(a) from unnest(e.aliases) a));

  if v_count > 1 then
    raise exception 'ambiguous entity "%": % matches, pass {"id": ...} instead', v_name, v_count;
  elsif v_count = 1 then
    return v_id;
  end if;

  if not p_allow_create then raise exception 'entity "%" not found', v_name; end if;
  if v_kind is null then
    raise exception 'entity "%" does not exist yet; pass {"name": "%", "kind": ...} to create it', v_name, v_name;
  end if;

  -- an entity first introduced by sensitive evidence is itself sensitive
  insert into entities (owner_id, kind, name, sensitivity, created_by)
  values (p_owner, v_kind, v_name, coalesce(p_sensitivity, 'normal'), p_actor) returning id into v_id;
  insert into events (owner_id, actor, client, op, entity_id, data)
  values (p_owner, p_actor, p_client, 'create_entity', v_id, jsonb_build_object('name', v_name, 'kind', v_kind));
  return v_id;
end $$;

-- ---------------------------------------------------------------------------
-- apply_claim: turn a pending row into current state. Internal only.
-- ---------------------------------------------------------------------------

create or replace function public.apply_claim(p_claim uuid, p_actor text, p_client text, p_reason text default null)
returns void
language plpgsql security definer set search_path = public as $$
declare
  c claims; t claims; p predicates; v_end date;
begin
  select * into c from claims where id = p_claim for update;
  if c.id is null then raise exception 'claim % not found', p_claim; end if;
  if c.status <> 'pending' then raise exception 'claim % is %, not pending', p_claim, c.status; end if;
  select * into p from predicates where key = c.predicate;
  -- one writer per (entity, predicate) slot at a time, so the conflict checks below can't race
  perform pg_advisory_xact_lock(hashtextextended(c.entity_id::text || ':' || c.predicate, 0));

  if c.op = 'assert' then
    -- exact duplicate of something already current
    if exists (select 1 from claims x
                where x.owner_id = c.owner_id and x.status = 'active' and x.id <> c.id
                  and x.entity_id = c.entity_id and x.predicate = c.predicate
                  and x.value_entity_id is not distinct from c.value_entity_id
                  and x.value_text      is not distinct from c.value_text
                  and x.value_date      is not distinct from c.value_date
                  and x.value_num       is not distinct from c.value_num
                  and x.value_enum      is not distinct from c.value_enum
                  and x.predicate <> 'note') then
      raise exception 'duplicate: an identical active claim already exists';
    end if;
    -- single-valued slot already filled: the caller must supersede instead
    if p.cardinality = 'one' and exists (
         select 1 from claims x
          where x.owner_id = c.owner_id and x.status = 'active' and x.id <> c.id
            and x.entity_id = c.entity_id and x.predicate = c.predicate
            and (x.valid_to is null or c.valid_from is null or x.valid_to > c.valid_from)) then
      raise exception 'slot_conflict: % already has an active "%" claim; use op "supersede" with its target_id',
        (select name from entities where id = c.entity_id), c.predicate;
    end if;
    update claims set status = 'active', decided_at = now() where id = c.id;

  elsif c.op = 'supersede' then
    select * into t from claims where id = c.target_id for update;
    if t.status <> 'active' then raise exception 'target claim % is no longer active', t.id; end if;
    v_end := greatest(coalesce(c.valid_from, current_date), coalesce(t.valid_from, '-infinity'::date));
    update claims set status = 'superseded', valid_to = coalesce(least(valid_to, v_end), v_end), decided_at = now()
     where id = t.id;
    update claims set status = 'active', decided_at = now() where id = c.id;
    insert into events (owner_id, actor, client, op, claim_id, reason, data)
    values (c.owner_id, p_actor, p_client, 'supersede', t.id, p_reason, jsonb_build_object('by', c.id));

  else -- retract
    select * into t from claims where id = c.target_id for update;
    if t.status <> 'active' then raise exception 'target claim % is no longer active', t.id; end if;
    v_end := greatest(coalesce(c.valid_to, current_date), coalesce(t.valid_from, '-infinity'::date));
    update claims set status = 'retracted', valid_to = v_end, decided_at = now() where id = t.id;
    update claims set status = 'retracted', decided_at = now() where id = c.id;
    insert into events (owner_id, actor, client, op, claim_id, reason, data)
    values (c.owner_id, p_actor, p_client, 'retract', t.id, p_reason, jsonb_build_object('by', c.id));
  end if;

  insert into events (owner_id, actor, client, op, claim_id, source_id, reason)
  values (c.owner_id, p_actor, p_client, 'accept', c.id, c.source_id, p_reason);

  -- derived summaries are now out of date
  update summaries set stale_since = coalesce(stale_since, now())
   where entity_id in (c.entity_id, c.value_entity_id);
  update entities set updated_at = now() where id in (c.entity_id, c.value_entity_id);
end $$;

-- ---------------------------------------------------------------------------
-- propose: the ONE write door for the app, the prompt bar, Claude, ChatGPT and importers.
-- All-or-nothing: any invalid op aborts the whole call (self-atlas rule).
-- Trust policy (decided 11 Dec): agents -> Inbox (pending); the user's own writes land directly.
-- ---------------------------------------------------------------------------

create or replace function public.propose(p_source jsonb, p_ops jsonb, p_client text default null)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_owner uuid := auth.uid();
  v_actor text := public.current_actor();
  v_is_agent boolean := public.caller_is_agent();
  s sources;
  o jsonb; i int := 0;
  v_op text; t claims; p predicates;
  v_entity uuid; v_entity_kind text;
  v_val_entity uuid; v_val_kind text; v_val_text text; v_val_date date; v_val_num numeric; v_val_unit text; v_val_enum text;
  v_text text; v_quote text; v_conf text; v_sens text; v_from date; v_to date; v_lineage uuid;
  v_id uuid; v_proj jsonb; v_proj_id uuid;
  v_results jsonb := '[]'::jsonb;
begin
  if v_owner is null then raise exception 'not authenticated'; end if;
  if jsonb_typeof(p_ops) <> 'array' or jsonb_array_length(p_ops) = 0 then
    raise exception 'ops must be a non-empty array';
  end if;
  if jsonb_array_length(p_ops) > 50 then raise exception 'at most 50 ops per call'; end if;
  if coalesce(trim(p_source->>'body'), '') = '' then raise exception 'source.body is required'; end if;
  if v_is_agent and (p_source->>'sensitivity' is null or p_source->>'confidence' is null) then
    -- unclassified sources are unsafe (self-atlas rule)
    raise exception 'agents must classify the source: source.sensitivity and source.confidence are required';
  end if;

  insert into sources (owner_id, kind, title, body, confidence, sensitivity, actor, client)
  values (v_owner,
          coalesce(p_source->>'kind', case when v_is_agent then 'chat' else 'typed' end),
          p_source->>'title', p_source->>'body',
          coalesce(p_source->>'confidence', 'confirmed'),
          coalesce(p_source->>'sensitivity', 'normal'),
          v_actor, p_client)
  returning * into s;

  for o in select value from jsonb_array_elements(p_ops) loop
    i := i + 1;
    v_op := coalesce(o->>'op', 'assert');
    if v_op not in ('assert','supersede','retract') then raise exception 'op %: unknown op "%"', i, v_op; end if;
    v_val_entity := null; v_val_text := null; v_val_date := null; v_val_num := null; v_val_unit := null; v_val_enum := null;
    t := null;

    if v_op in ('supersede','retract') then
      if o->>'target_id' is null then raise exception 'op %: % needs target_id', i, v_op; end if;
      select * into t from claims
       where id = (o->>'target_id')::uuid and owner_id = v_owner and status = 'active'
         and (not v_is_agent or sensitivity = 'normal');
      if t.id is null then raise exception 'op %: target claim % not found or not active', i, o->>'target_id'; end if;
    end if;

    if v_op = 'retract' then
      v_entity := t.entity_id;
      select * into p from predicates where key = t.predicate;
      v_val_entity := t.value_entity_id; v_val_text := t.value_text; v_val_date := t.value_date;
      v_val_num := t.value_num; v_val_unit := t.value_unit; v_val_enum := t.value_enum;
      v_text := coalesce(nullif(trim(o->>'text'), ''), 'No longer true: ' || t.text);
      v_sens := coalesce(o->>'sensitivity', t.sensitivity);
      if public.sensitivity_rank(v_sens) is null
         or public.sensitivity_rank(v_sens) < greatest(public.sensitivity_rank(s.sensitivity), public.sensitivity_rank(t.sensitivity)) then
        raise exception 'op %: retraction cannot be less sensitive than its source or target', i;
      end if;
    else
      select * into p from predicates
       where key = o->>'predicate' and (owner_id is null or owner_id = v_owner);
      if p.key is null then raise exception 'op %: unknown predicate "%"', i, o->>'predicate'; end if;

      v_sens := coalesce(o->>'sensitivity',
                  case when public.sensitivity_rank(p.min_sensitivity) > public.sensitivity_rank(s.sensitivity)
                       then p.min_sensitivity else s.sensitivity end);
      if public.sensitivity_rank(v_sens) is null then raise exception 'op %: bad sensitivity "%"', i, v_sens; end if;
      if public.sensitivity_rank(v_sens) < public.sensitivity_rank(s.sensitivity)
         or (public.sensitivity_rank(v_sens) = public.sensitivity_rank(s.sensitivity) and v_sens <> s.sensitivity)
         or public.sensitivity_rank(v_sens) < public.sensitivity_rank(p.min_sensitivity) then
        raise exception 'op %: sensitivity "%" would downgrade the source (%) or predicate minimum (%)',
          i, v_sens, s.sensitivity, p.min_sensitivity;
      end if;

      if v_op = 'supersede' and o->'entity' is null then
        v_entity := t.entity_id;
      else
        v_entity := public.resolve_entity(v_owner, o->'entity', v_actor, p_client, true, v_sens);
      end if;
      if v_op = 'supersede' and (v_entity <> t.entity_id or p.key <> t.predicate) then
        raise exception 'op %: supersede must keep the same entity and predicate as its target', i;
      end if;
      select kind into v_entity_kind from entities where id = v_entity;
      if not (v_entity_kind = any (p.subject_kinds) or '*' = any (p.subject_kinds)) then
        raise exception 'op %: predicate "%" does not apply to a %', i, p.key, v_entity_kind;
      end if;

      if o->'value' is null or o->'value' = 'null'::jsonb then
        raise exception 'op %: value is required', i;
      end if;
      case p.value_type
        when 'entity' then
          v_val_entity := public.resolve_entity(v_owner, o->'value', v_actor, p_client, true, v_sens);
          select kind into v_val_kind from entities where id = v_val_entity;
          if not (v_val_kind = any (p.object_kinds) or '*' = any (p.object_kinds)) then
            raise exception 'op %: "%" expects a % value, got a %', i, p.key, array_to_string(p.object_kinds, '/'), v_val_kind;
          end if;
        when 'text' then
          v_val_text := nullif(trim(o->>'value'), '');
          if v_val_text is null then raise exception 'op %: value must be non-empty text', i; end if;
        when 'date' then
          begin v_val_date := (o->>'value')::date;
          exception when others then raise exception 'op %: value must be a YYYY-MM-DD date', i; end;
        when 'number' then
          begin
            if jsonb_typeof(o->'value') = 'object' then
              v_val_num := (o->'value'->>'num')::numeric; v_val_unit := o->'value'->>'unit';
            else
              v_val_num := (o->>'value')::numeric;
            end if;
          exception when others then raise exception 'op %: value must be a number or {"num":..,"unit":..}', i; end;
        when 'enum' then
          v_val_enum := o->>'value';
          if not (v_val_enum = any (p.enum_values)) then
            raise exception 'op %: "%" must be one of %', i, p.key, array_to_string(p.enum_values, ', ');
          end if;
      end case;
      v_text := nullif(trim(o->>'text'), '');
      if v_text is null then raise exception 'op %: text (the readable statement) is required', i; end if;
    end if;

    if length(v_text) > 500 then raise exception 'op %: text is too long; one atomic claim per op', i; end if;

    -- Grounding: verbatim quote + lexical anchor.
    v_quote := o->>'quote';
    if coalesce(v_quote, '') = '' then raise exception 'op %: quote is required', i; end if;
    if position(v_quote in s.body) = 0 then
      raise exception 'op %: quote does not appear verbatim in the source', i;
    end if;
    if not public.has_lexical_anchor(v_text, v_quote) then
      raise exception 'op %: claim text shares no real word with its quote', i;
    end if;

    -- Monotonic safety: never more confident, never less sensitive than the source.
    v_conf := coalesce(o->>'confidence', s.confidence);
    if public.confidence_rank(v_conf) is null then raise exception 'op %: bad confidence "%"', i, v_conf; end if;
    if public.confidence_rank(v_conf) > public.confidence_rank(s.confidence) then
      raise exception 'op %: confidence "%" is stronger than the source''s "%"', i, v_conf, s.confidence;
    end if;
    if v_op in ('supersede','retract') and v_conf <> 'confirmed' then
      raise exception 'op %: corrections need confirmed evidence', i;
    end if;

    begin
      v_from := (o->>'valid_from')::date; v_to := (o->>'valid_to')::date;
    exception when others then raise exception 'op %: valid_from/valid_to must be YYYY-MM-DD', i; end;
    if v_op = 'retract' then v_from := t.valid_from; end if;
    v_lineage := coalesce(t.lineage_id, gen_random_uuid());

    insert into claims (owner_id, lineage_id, op, status, target_id, entity_id, predicate,
                        value_entity_id, value_text, value_date, value_num, value_unit, value_enum,
                        text, confidence, sensitivity, valid_from, valid_to,
                        source_id, quote, actor, client, embedding)
    values (v_owner, v_lineage, v_op, 'pending', t.id, v_entity, p.key,
            v_val_entity, v_val_text, v_val_date, v_val_num, v_val_unit, v_val_enum,
            v_text, v_conf, v_sens, v_from, v_to,
            s.id, v_quote, v_actor, p_client,
            case when jsonb_typeof(o->'embedding') = 'array' then (o->>'embedding')::extensions.vector end)
    returning id into v_id;

    insert into events (owner_id, actor, client, op, claim_id, source_id, reason)
    values (v_owner, v_actor, p_client, 'propose', v_id, s.id, o->>'reason');

    -- project tags
    for v_proj in select value from jsonb_array_elements(coalesce(o->'projects', '[]'::jsonb)) loop
      v_proj_id := public.resolve_entity(v_owner,
                     case when jsonb_typeof(v_proj) = 'string'
                          then jsonb_build_object('name', v_proj #>> '{}', 'kind', 'project') else v_proj end,
                     v_actor, p_client, true, v_sens);
      if (select kind from entities where id = v_proj_id) <> 'project' then
        raise exception 'op %: "%" is not a project', i, v_proj;
      end if;
      insert into claim_contexts (claim_id, project_id, owner_id, added_by)
      values (v_id, v_proj_id, v_owner, v_actor) on conflict do nothing;
    end loop;

    -- Fail fast for agents too: an assert into a filled single-valued slot will never be keepable.
    if v_op = 'assert' and p.cardinality = 'one' and exists (
         select 1 from claims x
          where x.owner_id = v_owner and x.status = 'active'
            and x.entity_id = v_entity and x.predicate = p.key
            and (not v_is_agent or x.sensitivity = 'normal')
            and (x.valid_to is null or v_from is null or x.valid_to > v_from)) then
      raise exception 'op %: slot_conflict: "%" already has an active value for this entity; use op "supersede" with its target_id', i, p.key;
    end if;

    if not v_is_agent then
      perform public.apply_claim(v_id, v_actor, p_client, o->>'reason');
    end if;

    v_results := v_results || jsonb_build_object(
      'id', v_id, 'op', v_op, 'predicate', p.key, 'text', v_text,
      'status', case when v_is_agent then 'pending' else (select status from claims where id = v_id) end);
  end loop;

  -- the source body holds the evidence verbatim, so it must be as protected as its most sensitive claim
  update sources set sensitivity = x.sens
    from (select case when count(distinct c.sensitivity) filter (where public.sensitivity_rank(c.sensitivity) = max_rank) > 1
                      then 'intimate'   -- e.g. health + financial in one source: protect above both
                      else max(c.sensitivity) filter (where public.sensitivity_rank(c.sensitivity) = max_rank) end as sens
            from claims c,
                 (select max(public.sensitivity_rank(sensitivity)) as max_rank from claims where source_id = s.id) m
           where c.source_id = s.id
           group by m.max_rank) x
   where sources.id = s.id and public.sensitivity_rank(x.sens) > public.sensitivity_rank(sources.sensitivity);

  return jsonb_build_object(
    'source_id', s.id,
    'routed', case when v_is_agent then 'inbox' else 'landed' end,
    'claims', v_results);
end $$;

-- ---------------------------------------------------------------------------
-- review: Keep / Nope on Inbox items. Humans only: an agent can never approve itself.
-- Each item is decided independently so one conflict doesn't sink the whole card.
-- ---------------------------------------------------------------------------

create or replace function public.review(p_claim_ids uuid[], p_decision text, p_reason text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_owner uuid := auth.uid();
  v_id uuid; v_out jsonb := '[]'::jsonb;
begin
  if v_owner is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot review their own proposals'; end if;
  if p_decision not in ('keep','nope') then raise exception 'decision must be keep or nope'; end if;

  for v_id in
    select id from claims
     where id = any (p_claim_ids) and owner_id = v_owner and status = 'pending'
     order by created_at
  loop
    begin
      if p_decision = 'keep' then
        perform public.apply_claim(v_id, 'user', 'bower-app', p_reason);
      else
        update claims set status = 'rejected', decided_at = now() where id = v_id;
        insert into events (owner_id, actor, client, op, claim_id, reason)
        values (v_owner, 'user', 'bower-app', 'reject', v_id, p_reason);
      end if;
      v_out := v_out || jsonb_build_object('id', v_id, 'ok', true);
    exception when others then
      v_out := v_out || jsonb_build_object('id', v_id, 'ok', false, 'error', sqlerrm);
    end;
  end loop;
  return v_out;
end $$;

-- ---------------------------------------------------------------------------
-- Read path. SECURITY INVOKER: RLS (including the agent ceiling) applies.
-- ---------------------------------------------------------------------------

-- The "line" summary tier: a template, never an LLM, always fresh.
create or replace function public.line_summary(p_entity uuid) returns text
language sql stable as $$
  select e.name || ': ' || e.kind
      || coalesce(', ' || (select c.value_enum from claims c
                            where c.entity_id = e.id and c.predicate = 'status' and public.is_current(c)
                            limit 1), '')
      || coalesce(', ' || (select left(c.text, 80) from claims c
                            where c.entity_id = e.id and c.predicate = 'goal' and public.is_current(c)
                            limit 1), '')
      || ', ' || (select count(*) from claims c where c.entity_id = e.id and public.is_current(c)) || ' facts'
      || ', changed ' || to_char(e.updated_at, 'YYYY-MM-DD')
  from entities e where e.id = p_entity
$$;

create or replace function public.search_claims(
  p_query text, p_embedding text default null, p_project uuid default null, p_limit int default 10
) returns table (
  claim_id uuid, entity_id uuid, entity_name text, entity_kind text, predicate text, text text,
  value_entity_name text, confidence text, sensitivity text, valid_from date, valid_to date,
  quote text, source_id uuid, actor text, score float8, entity_line text
)
language sql stable set search_path = public, extensions as $$
  with
  q as (select websearch_to_tsquery('simple', coalesce(p_query, '')) as tsq,
               ' ' || lower(regexp_replace(coalesce(p_query, ''), '[[:punct:]]', ' ', 'g')) || ' ' as padded),
  scope_entities as (            -- a project plus its part_of children
    select p_project as id where p_project is not null
    union
    select c.entity_id from claims c
     where p_project is not null and c.predicate = 'part_of' and c.value_entity_id = p_project and public.is_current(c)
  ),
  cur as (
    select c.* from claims c
     where c.owner_id = auth.uid() and public.is_current(c)
       and (p_project is null
            or c.entity_id in (select id from scope_entities)
            or c.value_entity_id in (select id from scope_entities)
            or exists (select 1 from claim_contexts x where x.claim_id = c.id and x.project_id in (select id from scope_entities)))
  ),
  fts as (
    select c.id, row_number() over (order by ts_rank(c.fts, q.tsq) desc) as rn
      from cur c, q where c.fts @@ q.tsq limit 50
  ),
  vec as (
    select c.id, row_number() over (order by c.embedding <=> p_embedding::vector) as rn
      from cur c where p_embedding is not null and c.embedding is not null
     order by c.embedding <=> p_embedding::vector limit 50
  ),
  named as (                     -- the query names an entity (exact name or alias, word-bounded)
    select e.id from entities e, q
     where e.owner_id = auth.uid() and e.merged_into is null
       and (position(' ' || lower(e.name) || ' ' in q.padded) > 0
            or exists (select 1 from unnest(e.aliases) a where position(' ' || lower(a) || ' ' in q.padded) > 0))
  ),
  ent as (
    select c.id, row_number() over (order by c.created_at desc) as rn
      from cur c where c.entity_id in (select id from named) or c.value_entity_id in (select id from named)
     limit 50
  ),
  fused as (
    select id, sum(1.0 / (60 + rn)) as score
      from (select * from fts union all select * from vec union all select * from ent) r
     group by id
  ),
  top_entities as (
    select c.entity_id as id from fused f join cur c on c.id = f.id
     group by c.entity_id order by max(f.score) desc limit 5
  ),
  hop as (                       -- 1-hop graph boost: facts linking to the top entities
    select c.id, 0.002::float8 as score from cur c
     where c.value_entity_id in (select id from top_entities)
       and c.id not in (select id from fused)
  ),
  ranked as (
    select id, score from fused union all select id, score from hop
  )
  select c.id, c.entity_id, e.name, e.kind, c.predicate, c.text,
         ve.name, c.confidence, c.sensitivity, c.valid_from, c.valid_to,
         c.quote, c.source_id, c.actor, r.score, public.line_summary(c.entity_id)
    from ranked r
    join cur c on c.id = r.id
    join entities e on e.id = c.entity_id
    left join entities ve on ve.id = c.value_entity_id
   order by r.score desc, public.confidence_rank(c.confidence) desc, c.created_at desc
   limit least(greatest(coalesce(p_limit, 10), 1), 50)
$$;

create or replace function public.get_entity(p_ref text, p_depth text default 'brief')
returns jsonb
language plpgsql stable set search_path = public as $$
declare
  v_owner uuid := auth.uid();
  e entities; v_matches jsonb; v_claims jsonb; v_inbound jsonb; v_tagged jsonb; v_children jsonb;
  v_summary summaries; v_changes jsonb; v_out jsonb;
begin
  if p_depth not in ('line','brief','full') then raise exception 'depth must be line, brief or full'; end if;

  if p_ref ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    select * into e from entities where id = p_ref::uuid and owner_id = v_owner;
  elsif lower(p_ref) in ('me','i','myself','self') then
    select * into e from entities where owner_id = v_owner and kind = 'self';
  else
    select jsonb_agg(jsonb_build_object('id', x.id, 'name', x.name, 'kind', x.kind))
      into v_matches
      from entities x
     where x.owner_id = v_owner and x.merged_into is null
       and (lower(x.name) = lower(p_ref) or lower(p_ref) = any (select lower(a) from unnest(x.aliases) a));
    if jsonb_array_length(coalesce(v_matches, '[]')) > 1 then
      return jsonb_build_object('ambiguous', true, 'candidates', v_matches);
    end if;
    if v_matches is not null then
      select * into e from entities where id = (v_matches->0->>'id')::uuid;
    end if;
  end if;
  if e.id is null then return jsonb_build_object('found', false); end if;

  v_out := jsonb_build_object(
    'found', true,
    'entity', jsonb_build_object('id', e.id, 'name', e.name, 'kind', e.kind, 'aliases', e.aliases),
    'line', public.line_summary(e.id));
  if p_depth = 'line' then return v_out; end if;

  select jsonb_agg(jsonb_build_object(
           'id', c.id, 'predicate', c.predicate, 'text', c.text, 'confidence', c.confidence,
           'value', coalesce(ve.name, c.value_text, c.value_enum, c.value_date::text, c.value_num::text || coalesce(' ' || c.value_unit, '')),
           'valid_from', c.valid_from, 'quote', c.quote)
         order by c.predicate, c.created_at desc)
    into v_claims
    from claims c left join entities ve on ve.id = c.value_entity_id
   where c.entity_id = e.id and public.is_current(c);

  select * into v_summary from summaries where entity_id = e.id and tier = 'brief' and scope = 'normal';

  if e.kind = 'project' then
    select jsonb_agg(jsonb_build_object('id', c.id, 'about', ce.name, 'text', c.text) order by c.created_at desc)
      into v_tagged
      from claim_contexts x join claims c on c.id = x.claim_id join entities ce on ce.id = c.entity_id
     where x.project_id = e.id and public.is_current(c) and c.entity_id <> e.id;
    select jsonb_agg(jsonb_build_object('id', ce.id, 'name', ce.name))
      into v_children
      from claims c join entities ce on ce.id = c.entity_id
     where c.predicate = 'part_of' and c.value_entity_id = e.id and public.is_current(c);
  end if;

  if v_summary.entity_id is not null and v_summary.stale_since is not null then
    select jsonb_agg(jsonb_build_object('id', c.id, 'text', c.text, 'status', c.status))
      into v_changes
      from claims c
     where (c.entity_id = e.id or c.value_entity_id = e.id) and c.decided_at > v_summary.generated_at;
  end if;

  v_out := v_out || jsonb_build_object(
    'pinned_brief', e.pinned_brief,
    'summary', case when v_summary.entity_id is null then null else jsonb_build_object(
                 'body', v_summary.body, 'cites', v_summary.cites, 'derived', true,
                 'generated_at', v_summary.generated_at, 'stale_since', v_summary.stale_since,
                 'changes_since', coalesce(v_changes, '[]')) end,
    'children', coalesce(v_children, '[]'),
    'pending_count', (select count(*) from claims c where c.entity_id = e.id and c.status = 'pending'));

  if p_depth = 'brief' then
    -- no summary yet: fall back to the 15 most recent facts, so brief is never empty
    return v_out || jsonb_build_object(
      'claims', case when v_summary.entity_id is null
                     then (select jsonb_agg(x) from (select jsonb_array_elements(coalesce(v_claims, '[]')) x limit 15) s)
                     else null end,
      'tagged', (select jsonb_agg(x) from (select jsonb_array_elements(coalesce(v_tagged, '[]')) x limit 15) s));
  end if;

  select jsonb_agg(jsonb_build_object('id', c.id, 'from', se.name, 'predicate', c.predicate, 'text', c.text))
    into v_inbound
    from claims c join entities se on se.id = c.entity_id
   where c.value_entity_id = e.id and public.is_current(c);

  return v_out || jsonb_build_object(
    'claims', coalesce(v_claims, '[]'), 'inbound', coalesce(v_inbound, '[]'), 'tagged', coalesce(v_tagged, '[]'));
end $$;

-- Version chain with who did what and why.
create or replace function public.claim_history(p_claim uuid) returns jsonb
language sql stable set search_path = public as $$
  with lin as (select lineage_id from claims where id = p_claim and owner_id = auth.uid())
  select jsonb_build_object(
    'versions', (select jsonb_agg(jsonb_build_object(
                   'id', c.id, 'op', c.op, 'status', c.status, 'text', c.text,
                   'valid_from', c.valid_from, 'valid_to', c.valid_to,
                   'actor', c.actor, 'client', c.client, 'quote', c.quote,
                   'created_at', c.created_at, 'decided_at', c.decided_at) order by c.created_at)
                 from claims c where c.lineage_id = (select lineage_id from lin)),
    'events', (select jsonb_agg(jsonb_build_object(
                 'at', ev.at, 'op', ev.op, 'actor', ev.actor, 'client', ev.client,
                 'claim_id', ev.claim_id, 'reason', ev.reason) order by ev.at)
               from events ev
              where ev.claim_id in (select id from claims where lineage_id = (select lineage_id from lin))))
$$;

-- What did I believe on a given day?
create or replace function public.claims_as_of(p_entity uuid, p_day date) returns setof public.claims
language sql stable set search_path = public as $$
  select * from claims c
   where c.entity_id = p_entity and c.owner_id = auth.uid()
     and c.op <> 'retract' and c.decided_at is not null
     and c.status in ('active','superseded','retracted')
     and (c.valid_from is null or c.valid_from <= p_day)
     and (c.valid_to is null or c.valid_to > p_day)
$$;

-- Backfill embeddings for claims written without one (e.g. from the app, or after a cold-start timeout).
-- Only fills empty embeddings on the caller's own visible claims; can't touch anything else.
create or replace function public.set_embeddings(p_items jsonb) returns int
language plpgsql security definer set search_path = public, extensions as $$
declare v_n int;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  update claims c set embedding = (x->>'embedding')::extensions.vector
    from jsonb_array_elements(p_items) x
   where c.id = (x->>'id')::uuid and c.owner_id = auth.uid() and c.embedding is null
     and (not public.caller_is_agent() or c.sensitivity = 'normal');
  get diagnostics v_n = row_count;
  return v_n;
end $$;

-- ---------------------------------------------------------------------------
-- Widgets: stale facts and slot conflicts. Plain SQL views, computed on read, no cron needed.
-- ---------------------------------------------------------------------------

create or replace view public.stale_claims with (security_invoker = true) as
  select c.id, c.entity_id, c.predicate, c.text,
         coalesce(c.valid_from, c.created_at::date) + p.stale_after as stale_on
    from claims c join predicates p on p.key = c.predicate
   where c.status = 'active' and p.stale_after is not null
     and coalesce(c.valid_from, c.created_at::date) + p.stale_after < current_date;

create or replace view public.slot_conflicts with (security_invoker = true) as
  select c.owner_id, c.entity_id, c.predicate, array_agg(c.id order by c.created_at) as claim_ids
    from claims c join predicates p on p.key = c.predicate
   where p.cardinality = 'one' and public.is_current(c)
   group by c.owner_id, c.entity_id, c.predicate
  having count(*) > 1;

-- ---------------------------------------------------------------------------
-- Grants
-- ---------------------------------------------------------------------------

revoke execute on all functions in schema public from public, anon;
grant execute on function public.propose(jsonb, jsonb, text)              to authenticated;
grant execute on function public.review(uuid[], text, text)               to authenticated;
grant execute on function public.search_claims(text, text, uuid, int)     to authenticated;
grant execute on function public.get_entity(text, text)                   to authenticated;
grant execute on function public.claim_history(uuid)                      to authenticated;
grant execute on function public.set_embeddings(jsonb)                    to authenticated;
grant execute on function public.claims_as_of(uuid, date)                 to authenticated;
grant execute on function public.line_summary(uuid)                       to authenticated;
grant execute on function public.is_current(public.claims)                to authenticated;
grant execute on function public.caller_is_agent()                        to authenticated;
grant execute on function public.current_actor()                          to authenticated;
grant execute on function public.confidence_rank(text)                    to authenticated;
grant execute on function public.sensitivity_rank(text)                   to authenticated;
grant execute on function public.word_tokens(text)                        to authenticated;
grant execute on function public.has_lexical_anchor(text, text)           to authenticated;
-- internal only: Supabase grants execute to authenticated by default, so revoke explicitly
revoke execute on function public.apply_claim(uuid, text, text, text)                 from authenticated;
revoke execute on function public.resolve_entity(uuid, jsonb, text, text, boolean, text) from authenticated;
revoke execute on function public.ensure_self(uuid)                                   from authenticated;
grant select on public.stale_claims, public.slot_conflicts to authenticated;
