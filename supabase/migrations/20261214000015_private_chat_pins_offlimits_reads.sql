-- 1. The in-app chat reads Private memories. It's the user's own app asking, so the Shared-only
--    ceiling now applies to connectors (OAuth agents) only. The chat still writes like an agent:
--    Inbox routing, no review, no settings. A client can't claim to be the chat with an OAuth
--    token: any token with a client_id stays Shared-only whatever headers it sends.
-- 2. Pins and the topic summary you write yourself (entities.pinned_brief) are saved on the server.
-- 3. Off-limits topics: a per-user list that agents (connectors and the chat) can't save memories
--    about. Users can still save anything themselves.
-- 4. Read log: every read a connector or the chat makes is logged, so the app can show
--    "last read by Claude, 2h ago" and how often a memory was used.

-- ===== 1. who sees Private =================================================
create or replace function public.caller_is_chat() returns boolean
language sql stable as $$
  select coalesce(auth.jwt() ->> 'client_id', '') = '' and public.chat_agent_header() = 'chat'
$$;

-- True when the caller may read a row of this sensitivity.
create or replace function public.caller_sees(p_sensitivity text) returns boolean
language sql stable as $$
  select p_sensitivity = 'normal' or not public.caller_is_agent() or public.caller_is_chat()
$$;

grant execute on function public.caller_is_chat()      to authenticated;
grant execute on function public.caller_sees(text)     to authenticated;

drop policy agent_ceiling on public.claims;
drop policy agent_ceiling on public.sources;
drop policy agent_ceiling on public.entities;
create policy agent_ceiling on public.claims   as restrictive for select to authenticated using (public.caller_sees(sensitivity));
create policy agent_ceiling on public.sources  as restrictive for select to authenticated using (public.caller_sees(sensitivity));
create policy agent_ceiling on public.entities as restrictive for select to authenticated using (public.caller_sees(sensitivity));

-- propose_inner and set_embeddings spell the old ceiling out. Swap in caller_sees without copying
-- their long bodies; each swap must hit the expected number of times or the migration fails.
do $$
declare v_def text; v_new text;
begin
  v_def := pg_get_functiondef('public.propose_inner(jsonb, jsonb, text)'::regprocedure);
  v_new := replace(replace(v_def,
             '(not v_is_agent or sensitivity = ''normal'')', 'public.caller_sees(sensitivity)'),
             '(not v_is_agent or x.sensitivity = ''normal'')', 'public.caller_sees(x.sensitivity)');
  if position('(not v_is_agent or sensitivity = ''normal'')' in v_def) = 0
     or position('(not v_is_agent or x.sensitivity = ''normal'')' in v_def) = 0
     or position('v_is_agent or' in v_new) > 0 then
    raise exception 'propose_inner: ceiling checks not found as expected';
  end if;
  execute v_new;

  v_def := pg_get_functiondef('public.set_embeddings(jsonb)'::regprocedure);
  v_new := replace(v_def, '(not public.caller_is_agent() or c.sensitivity = ''normal'')', 'public.caller_sees(c.sensitivity)');
  if v_new = v_def then raise exception 'set_embeddings: ceiling check not found'; end if;
  execute v_new;
end $$;

-- Chat history now shows Private references too: they're the owner's own memories.
create or replace function public.chat_live_references(p_conversation uuid, p_refs jsonb) returns jsonb
language sql stable security invoker set search_path = public as $$
  select jsonb_build_object(
    'entities', coalesce((
      select jsonb_agg(jsonb_build_object('id', e.id) order by r.ord)
        from jsonb_array_elements(coalesce(p_refs->'entities', '[]')) with ordinality r(v, ord)
        join entities e on e.id = (r.v->>'id')::uuid
       where e.merged_into is null), '[]'),
    'claims', coalesce((
      select jsonb_agg(jsonb_build_object('id', c.id, 'entity_id', c.entity_id) order by r.ord)
        from jsonb_array_elements(coalesce(p_refs->'claims', '[]')) with ordinality r(v, ord)
        join claims c on c.id = (r.v->>'id')::uuid
       where c.status in ('active', 'pending')), '[]'))
$$;

create or replace function public.chat_live_actions(p_actions jsonb) returns jsonb
language sql stable security invoker set search_path = public as $$
  select coalesce(jsonb_agg(a.v order by a.ord), '[]')
    from jsonb_array_elements(coalesce(p_actions, '[]')) with ordinality a(v, ord)
   where (a.v->>'type' = 'review_inbox')
      or (a.v->>'type' = 'open_topic' and exists (
            select 1 from entities e where e.id = (a.v->>'entity_id')::uuid and e.merged_into is null))
$$;

-- ===== 2. pins and your own topic summary ==================================
alter table public.entities add column pinned_at timestamptz;
create index entities_owner_pinned on public.entities (owner_id, pinned_at) where pinned_at is not null;

create or replace function public.set_pinned(p_entity uuid, p_pinned boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e entities;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot pin topics'; end if;
  if p_pinned is null then raise exception 'p_pinned must be true or false'; end if;
  update entities
     set pinned_at = case when p_pinned then coalesce(pinned_at, now()) end
   where id = p_entity and owner_id = auth.uid() and merged_into is null
  returning * into e;
  if e.id is null then raise exception 'topic not found'; end if;
  return jsonb_build_object('id', e.id, 'pinned', e.pinned_at is not null, 'pinned_at', e.pinned_at);
end $$;

-- Writes the summary you wrote yourself. Empty or null clears it, and the generated one shows again.
create or replace function public.set_topic_brief(p_entity uuid, p_brief text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e entities; v_brief text := nullif(trim(coalesce(p_brief, '')), '');
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot write topic summaries'; end if;
  if length(v_brief) > 4000 then raise exception 'summary is too long (4000 characters at most)'; end if;
  update entities set pinned_brief = v_brief, updated_at = now()
   where id = p_entity and owner_id = auth.uid() and merged_into is null
  returning * into e;
  if e.id is null then raise exception 'topic not found'; end if;
  return jsonb_build_object('id', e.id, 'pinned_brief', e.pinned_brief, 'updated_at', e.updated_at);
end $$;

revoke execute on function public.set_pinned(uuid, boolean)    from public, anon;
revoke execute on function public.set_topic_brief(uuid, text)  from public, anon;
grant  execute on function public.set_pinned(uuid, boolean)    to authenticated;
grant  execute on function public.set_topic_brief(uuid, text)  to authenticated;

-- ===== 3. off-limits topics ================================================
alter table public.user_settings add column off_limits text[] not null default '{}';

create or replace function public.get_settings() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot read settings'; end if;
  return jsonb_build_object(
    'auto_add', public.auto_add_on(auth.uid()),
    'off_limits', to_jsonb(coalesce((select off_limits from user_settings where owner_id = auth.uid()), '{}')));
end $$;

-- Replaces the whole list. Trimmed, deduplicated ignoring case (first spelling wins), order kept.
create or replace function public.set_off_limits(p_topics text[]) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_clean text[];
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot change settings'; end if;
  select coalesce(array_agg(t order by first), '{}') into v_clean
    from (select (array_agg(trim(x) order by ord))[1] as t, min(ord) as first
            from unnest(coalesce(p_topics, '{}')) with ordinality u(x, ord)
           where trim(x) <> ''
           group by lower(trim(x))) d;
  if cardinality(v_clean) > 100 then raise exception 'at most 100 off-limits topics'; end if;
  if exists (select 1 from unnest(v_clean) t where length(t) > 80) then
    raise exception 'a topic can be 80 characters at most';
  end if;
  insert into user_settings (owner_id, off_limits) values (auth.uid(), v_clean)
  on conflict (owner_id) do update set off_limits = excluded.off_limits, updated_at = now();
  return public.get_settings();
end $$;

-- The first off-limits topic a piece of text touches, or null. A topic matches at the start of a
-- word ("health" catches "healthcare"); a few topic words also stand for a sensitivity class.
create or replace function public.off_limits_hit(p_owner uuid, p_text text, p_sensitivity text default null)
returns text
language sql stable security definer set search_path = public as $$
  select t
    from user_settings s, unnest(s.off_limits) with ordinality u(t, ord)
   where s.owner_id = p_owner
     and (lower(coalesce(p_text, '')) ~ ('\m' || regexp_replace(lower(t), '([.^$*+?()\[\]{}|\\-])', '\\\1', 'g'))
          or (p_sensitivity = 'health'    and lower(t) in ('health', 'medical', 'medicine'))
          or (p_sensitivity = 'financial' and lower(t) in ('money', 'finance', 'finances', 'financial'))
          or (p_sensitivity = 'intimate'  and lower(t) in ('sex', 'intimate', 'intimacy')))
   order by ord
   limit 1
$$;
revoke execute on function public.off_limits_hit(uuid, text, text) from public, anon, authenticated;

-- propose checks every new claim an agent wrote before Auto-add keeps anything. A hit fails the
-- whole call, so the source and every op roll back. Retractions are fine: removing is never blocked.
-- Same as the Auto-add wrapper in 20261213000009 plus the check.
create or replace function public.propose(p_source jsonb, p_ops jsonb, p_client text default null)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_res jsonb; v_hit text; v_actor text;
  v_claims jsonb := '[]'::jsonb; c jsonb; v_status text;
  v_landed int := 0; v_waiting int := 0;
begin
  v_res := public.propose_inner(p_source, p_ops, p_client);
  if not public.caller_is_agent() then return v_res; end if;

  select h into v_hit
    from jsonb_array_elements(v_res->'claims') r(j)
    join claims x on x.id = (r.j->>'id')::uuid
    join entities e on e.id = x.entity_id
    left join entities ve on ve.id = x.value_entity_id
    left join predicates p on p.key = x.predicate
    cross join lateral (select public.off_limits_hit(x.owner_id,
         concat_ws(' ', x.text, x.value_text, x.value_enum, e.name, array_to_string(e.aliases, ' '),
                   ve.name, array_to_string(ve.aliases, ' '), p.label,
                   (select string_agg(pe.name, ' ') from claim_contexts cc join entities pe on pe.id = cc.project_id
                     where cc.claim_id = x.id)),
         x.sensitivity) as h) hit
   where x.op <> 'retract' and hit.h is not null
   limit 1;
  if v_hit is not null then
    raise exception 'off_limits: the user marked "%" off-limits, so memories about it can''t be saved. Don''t retry or rephrase it.', v_hit;
  end if;

  if not public.auto_add_on(auth.uid()) then return v_res; end if;
  v_actor := public.current_actor();
  for c in select * from jsonb_array_elements(v_res->'claims') loop
    v_status := 'pending';
    if c->>'op' in ('assert', 'supersede') then
      begin
        perform public.apply_claim((c->>'id')::uuid, v_actor, 'auto-add', 'Auto-add is on');
        select status into v_status from claims where id = (c->>'id')::uuid;
      exception when others then
        v_status := 'pending';   -- leave it in the Inbox for the user
      end;
    end if;
    if v_status = 'pending' then v_waiting := v_waiting + 1; else v_landed := v_landed + 1; end if;
    v_claims := v_claims || (c || jsonb_build_object('status', v_status));
  end loop;

  return v_res || jsonb_build_object(
    'routed', case when v_waiting = 0 then 'landed' when v_landed = 0 then 'inbox' else 'mixed' end,
    'claims', v_claims);
end $$;

revoke execute on function public.set_off_limits(text[])        from public, anon;
revoke execute on function public.propose(jsonb, jsonb, text)   from public, anon;
grant  execute on function public.set_off_limits(text[])        to authenticated;
grant  execute on function public.propose(jsonb, jsonb, text)   to authenticated;

-- ===== 4. read log =========================================================
create table public.agent_reads (
  id         bigint generated always as identity primary key,
  owner_id   uuid not null references auth.users(id) on delete cascade,
  actor      text not null,                -- agent:<oauth client_id> or agent:brainch-chat
  tool       text not null check (length(tool) between 1 and 40),
  claim_ids  uuid[] not null default '{}',
  entity_ids uuid[] not null default '{}',
  at         timestamptz not null default now()
);
create index agent_reads_owner_at on public.agent_reads (owner_id, at desc);
create index agent_reads_claims on public.agent_reads using gin (claim_ids);
create index agent_reads_entities on public.agent_reads using gin (entity_ids);

alter table public.agent_reads enable row level security;
create policy agent_reads_own on public.agent_reads for select to authenticated
  using (owner_id = auth.uid() and not public.caller_is_agent());
revoke insert, update, delete on public.agent_reads from anon, authenticated;
grant select on public.agent_reads to authenticated;

-- Called by the MCP server and the chat after a read tool returns. Only agents log, only ids the
-- caller can actually see are kept, and rows older than 180 days are dropped as new ones come in.
create or replace function public.log_read(p_tool text, p_claim_ids uuid[] default '{}', p_entity_ids uuid[] default '{}')
returns void
language plpgsql security definer set search_path = public as $$
declare v_owner uuid := auth.uid();
begin
  if v_owner is null or not public.caller_is_agent() then return; end if;
  insert into agent_reads (owner_id, actor, tool, claim_ids, entity_ids)
  values (v_owner, public.current_actor(), left(coalesce(nullif(trim(p_tool), ''), 'read'), 40),
          coalesce(array(select c.id from claims c
                          where c.id = any(coalesce(p_claim_ids, '{}')) and c.owner_id = v_owner
                            and public.caller_sees(c.sensitivity) limit 200), '{}'),
          coalesce(array(select e.id from entities e
                          where e.id = any(coalesce(p_entity_ids, '{}')) and e.owner_id = v_owner
                            and public.caller_sees(e.sensitivity) limit 100), '{}'));
  delete from agent_reads where owner_id = v_owner and at < now() - interval '180 days';
end $$;

-- One row per reader: last read and counts, for the Connectors list. client_id matches the
-- OAuth grant's client id; the chat has client_id null.
create or replace function public.connector_reads() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot read the read log'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'actor', r.actor,
             'client_id', case when r.actor like 'agent:%' and r.actor <> 'agent:brainch-chat' then substr(r.actor, 7) end,
             'name', public.actor_label(r.actor, null),
             'last_read_at', r.last_at, 'reads_7d', r.week, 'reads_total', r.total) order by r.last_at desc)
      from (select actor, max(at) as last_at, count(*) filter (where at > now() - interval '7 days') as week,
                   count(*) as total
              from agent_reads where owner_id = auth.uid() group by actor) r), '[]'::jsonb);
end $$;

-- Who read one memory (p_claim) or anything in one topic (p_entity), and how often.
create or replace function public.memory_reads(p_claim uuid default null, p_entity uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot read the read log'; end if;
  if (p_claim is null) = (p_entity is null) then raise exception 'pass exactly one of p_claim or p_entity'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'actor', r.actor, 'name', public.actor_label(r.actor, null),
             'count', r.n, 'last_read_at', r.last_at) order by r.n desc, r.last_at desc)
      from (select actor, count(*) as n, max(at) as last_at
              from agent_reads
             where owner_id = auth.uid()
               and ((p_claim is not null and claim_ids @> array[p_claim])
                 or (p_entity is not null and (entity_ids @> array[p_entity]
                      or claim_ids && array(select id from claims where entity_id = p_entity and owner_id = auth.uid()))))
             group by actor) r), '[]'::jsonb);
end $$;

revoke execute on function public.log_read(text, uuid[], uuid[])   from public, anon;
revoke execute on function public.connector_reads()                from public, anon;
revoke execute on function public.memory_reads(uuid, uuid)         from public, anon;
grant  execute on function public.log_read(text, uuid[], uuid[])   to authenticated;
grant  execute on function public.connector_reads()                to authenticated;
grant  execute on function public.memory_reads(uuid, uuid)         to authenticated;
