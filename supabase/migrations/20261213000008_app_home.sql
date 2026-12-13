-- What the app's home and You screens need, each in one call:
--   home_stats      the three home numbers (to keep, this week, to check) + the privacy ring
--   claim_checks    "might be out of date": stale facts (per-predicate stale_after) and
--                   single-value slot conflicts, with a plain reason for each
--   inbox_cards     pending claims grouped one card per source, for Keep / Toss
--   confirm_claims  "Still true": appends a `confirm` event, which restarts the stale clock
--   retire_claims   "Retire": a user retraction through propose, so it keeps a source + quote
-- Nothing here updates or deletes rows in place: confirm and retire only append events/claims.

-- ---------------------------------------------------------------------------
-- events learn a `confirm` op ("still true"). Widening the check is non-destructive.
-- ---------------------------------------------------------------------------

alter table public.events drop constraint events_op_check;
alter table public.events add constraint events_op_check
  check (op in ('propose','accept','reject','supersede','retract','tag','create_entity','merge','confirm'));
create index if not exists events_confirm on public.events (claim_id, at) where op = 'confirm';

-- ---------------------------------------------------------------------------
-- Freshness: a fact is as fresh as its validity start (or creation) or its latest "still true".
-- ---------------------------------------------------------------------------

create or replace function public.last_confirmed(c public.claims) returns date
language sql stable set search_path = public as $$
  select greatest(coalesce(c.valid_from, c.created_at::date),
                  (select max(e.at)::date from events e where e.claim_id = c.id and e.op = 'confirm'))
$$;

-- Same columns as before, now restarted by confirm events.
create or replace view public.stale_claims with (security_invoker = true) as
  select c.id, c.entity_id, c.predicate, c.text,
         public.last_confirmed(c) + p.stale_after as stale_on
    from claims c join predicates p on p.key = c.predicate
   where c.status = 'active' and p.stale_after is not null
     and (public.last_confirmed(c) + p.stale_after)::date <= current_date;

-- A readable name for whoever wrote something: the OAuth app's name for agents ("Claude"),
-- "Import" for importers, "You" for the user. Security definer only to read auth.oauth_clients.
create or replace function public.actor_label(p_actor text, p_client text) returns text
language plpgsql stable security definer set search_path = public as $$
declare v_name text;
begin
  if p_actor like 'agent:%' then
    begin
      execute 'select client_name from auth.oauth_clients where id::text = $1'
         into v_name using substr(p_actor, 7);
    exception when others then v_name := null;   -- no OAuth server (tests) or a bad id
    end;
    return coalesce(nullif(trim(v_name), ''), 'An agent');
  elsif p_actor like 'importer:%' or coalesce(p_client, '') ilike '%import%' then
    return 'Import';
  end if;
  return 'You';
end $$;

-- ---------------------------------------------------------------------------
-- claim_checks: the "might be out of date" list. SECURITY INVOKER, so agents only see normal.
-- Conflicts first (they're certainly wrong somewhere), then stale facts, most overdue first.
-- ---------------------------------------------------------------------------

create or replace function public.claim_checks(p_limit int default 50)
returns table (
  kind text, claim_id uuid, entity_id uuid, subject text, predicate text, predicate_label text,
  text text, sensitivity text, last_confirmed date, due_on date, reason text, other_claim_ids uuid[]
)
language sql stable set search_path = public as $$
  with
  cur as (
    select c.*, p.label, p.cardinality, p.stale_after, public.last_confirmed(c) as lc
      from claims c join predicates p on p.key = c.predicate
     where c.owner_id = auth.uid() and c.status = 'active' and public.is_current(c)
  ),
  slots as (
    select c.entity_id, c.predicate, array_agg(c.id order by c.created_at) as ids
      from cur c where c.cardinality = 'one'
     group by c.entity_id, c.predicate having count(*) > 1
  ),
  conflicts as (
    select 'conflict'::text as kind, c.id, c.entity_id, c.predicate, c.label, c.text, c.sensitivity, c.lc,
           null::date as due_on,
           'Conflicts with: ' || (select string_agg(left(o.text, 80), '; ') from cur o
                                   where o.id = any (s.ids) and o.id <> c.id) as reason,
           array_remove(s.ids, c.id) as others,
           0 as rank_group
      from cur c join slots s on s.entity_id = c.entity_id and s.predicate = c.predicate
  ),
  stale as (
    select 'stale'::text, c.id, c.entity_id, c.predicate, c.label, c.text, c.sensitivity, c.lc,
           (c.lc + c.stale_after)::date,
           'Last confirmed ' || to_char(c.lc, 'FMMonth YYYY'),
           '{}'::uuid[],
           1
      from cur c
     where c.stale_after is not null and (c.lc + c.stale_after)::date <= current_date
       and c.id not in (select x.id from conflicts x)
  ),
  allx as (select * from conflicts union all select * from stale)
  select x.kind, x.id, x.entity_id, e.name, x.predicate, x.label, x.text, x.sensitivity,
         x.lc, x.due_on, x.reason, x.others
    from allx x join entities e on e.id = x.entity_id
   order by x.rank_group, x.due_on nulls first, x.lc
   limit least(greatest(coalesce(p_limit, 50), 1), 500)
$$;

-- ---------------------------------------------------------------------------
-- home_stats: everything the home cards and the privacy ring show, in one call.
-- p_since = when the app was last opened (defaults to 24 h ago) for "since you were here".
-- ---------------------------------------------------------------------------

create or replace function public.home_stats(p_since timestamptz default null)
returns jsonb
language plpgsql stable set search_path = public as $$
declare
  v_owner uuid := auth.uid();
  v_since timestamptz := coalesce(p_since, now() - interval '1 day');
  v_week  timestamptz := now() - interval '7 days';
  v_vis jsonb; v_inbox jsonb; v_writers jsonb; v_week_n int; v_top text;
  v_checks jsonb; v_check_n int; v_check_new int; v_new_agents int;
begin
  if v_owner is null then raise exception 'not authenticated'; end if;

  -- privacy ring: current facts by sensitivity; only `normal` is readable by agents
  select jsonb_build_object(
           'normal',    count(*) filter (where sensitivity = 'normal'),
           'private',   count(*) filter (where sensitivity = 'private'),
           'financial', count(*) filter (where sensitivity = 'financial'),
           'health',    count(*) filter (where sensitivity = 'health'),
           'intimate',  count(*) filter (where sensitivity = 'intimate'),
           'total',     count(*),
           'visible_to_agents', count(*) filter (where sensitivity = 'normal'),
           'private_total',     count(*) filter (where sensitivity <> 'normal'))
    into v_vis
    from claims c where c.owner_id = v_owner and c.status = 'active' and public.is_current(c);

  -- inbox: pending claims, the cards they make (one per source), and ones waiting over a week
  select jsonb_build_object(
           'pending', count(*),
           'cards',   count(distinct source_id),
           'stale',   count(*) filter (where created_at < v_week),
           'oldest',  min(created_at))
    into v_inbox
    from claims where owner_id = v_owner and status = 'pending';

  -- this week: memories that entered memory (landed or kept) in the last 7 days, by writer
  with wk as (
    select c.actor, c.client, c.entity_id from claims c
     where c.owner_id = v_owner and c.decided_at >= v_week and c.op <> 'retract'
       and c.status in ('active','superseded','retracted')
  )
  select (select count(*) from wk),
         (select e.name from wk join entities e on e.id = wk.entity_id
           where e.kind <> 'self' group by e.name order by count(*) desc, e.name limit 1),
         (select coalesce(jsonb_agg(w order by (w->>'count')::int desc, w->>'name'), '[]')
            from (select jsonb_build_object('name', name, 'actor', actor,
                                            'is_agent', actor like 'agent:%', 'count', count(*)) as w
                    from (select public.actor_label(actor, client) as name, actor from wk) l
                   group by name, actor) g)
    into v_week_n, v_top, v_writers;

  select count(*), count(*) filter (where due_on is null or due_on > v_since::date)
    into v_check_n, v_check_new
    from public.claim_checks(500);
  select coalesce(jsonb_agg(to_jsonb(x)), '[]') into v_checks
    from (select * from public.claim_checks(20)) x;

  select count(*) into v_new_agents from claims
   where owner_id = v_owner and status = 'pending' and actor like 'agent:%' and created_at >= v_since;

  return jsonb_build_object(
    'visibility', v_vis,
    'inbox', v_inbox,
    'week', jsonb_build_object('new_memories', v_week_n, 'top_subject', v_top, 'writers', v_writers),
    'checks', jsonb_build_object('count', v_check_n, 'items', v_checks),
    'since_last_visit', jsonb_build_object('since', v_since, 'new_from_agents', v_new_agents, 'to_check', v_check_new),
    'generated_at', now());
end $$;

-- ---------------------------------------------------------------------------
-- inbox_cards: pending claims, one card per source, newest first.
-- ---------------------------------------------------------------------------

create or replace function public.inbox_cards(p_limit int default 20)
returns jsonb
language sql stable set search_path = public as $$
  select coalesce(jsonb_agg(card order by (card->>'proposed_at') desc), '[]')
  from (
    select jsonb_build_object(
             'source_id', s.id, 'title', s.title, 'kind', s.kind, 'body', s.body,
             'sensitivity', s.sensitivity, 'confidence', s.confidence,
             'writer', public.actor_label(s.actor, s.client), 'actor', s.actor, 'client', s.client,
             'proposed_at', max(c.created_at),
             'claims', jsonb_agg(jsonb_build_object(
                 'id', c.id, 'op', c.op, 'predicate', c.predicate, 'text', c.text, 'quote', c.quote,
                 'entity', jsonb_build_object('id', e.id, 'name', e.name, 'kind', e.kind),
                 'value', coalesce(ve.name, c.value_text, c.value_enum, c.value_date::text,
                                   c.value_num::text || coalesce(' ' || c.value_unit, '')),
                 'confidence', c.confidence, 'sensitivity', c.sensitivity,
                 'valid_from', c.valid_from, 'valid_to', c.valid_to,
                 'replaces', case when t.id is null then null
                                  else jsonb_build_object('id', t.id, 'text', t.text) end,
                 'projects', (select coalesce(jsonb_agg(pe.name), '[]') from claim_contexts x
                                join entities pe on pe.id = x.project_id where x.claim_id = c.id))
               order by c.created_at)) as card
      from claims c
      join sources s on s.id = c.source_id
      join entities e on e.id = c.entity_id
      left join entities ve on ve.id = c.value_entity_id
      left join claims t on t.id = c.target_id
     where c.owner_id = auth.uid() and c.status = 'pending'
     group by s.id
     order by max(c.created_at) desc
     limit least(greatest(coalesce(p_limit, 20), 1), 100)
  ) cards
$$;

-- ---------------------------------------------------------------------------
-- review: Keep / Toss. Same as before, plus "toss" as the app's word for "nope".
-- ---------------------------------------------------------------------------

create or replace function public.review(p_claim_ids uuid[], p_decision text, p_reason text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_owner uuid := auth.uid();
  v_decision text := case p_decision when 'toss' then 'nope' else p_decision end;
  v_id uuid; v_out jsonb := '[]'::jsonb;
begin
  if v_owner is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot review their own proposals'; end if;
  if v_decision not in ('keep','nope') then raise exception 'decision must be keep or toss'; end if;

  for v_id in
    select id from claims
     where id = any (p_claim_ids) and owner_id = v_owner and status = 'pending'
     order by created_at
  loop
    begin
      if v_decision = 'keep' then
        perform public.apply_claim(v_id, 'user', 'app', p_reason);
      else
        update claims set status = 'rejected', decided_at = now() where id = v_id;
        insert into events (owner_id, actor, client, op, claim_id, reason)
        values (v_owner, 'user', 'app', 'reject', v_id, p_reason);
      end if;
      v_out := v_out || jsonb_build_object('id', v_id, 'ok', true);
    exception when others then
      v_out := v_out || jsonb_build_object('id', v_id, 'ok', false, 'error', sqlerrm);
    end;
  end loop;
  return v_out;
end $$;

-- ---------------------------------------------------------------------------
-- confirm_claims: "Still true". Humans only: an agent can't keep a fact fresh on its own.
-- ---------------------------------------------------------------------------

create or replace function public.confirm_claims(p_claim_ids uuid[], p_reason text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_owner uuid := auth.uid();
  v_id uuid; c claims; v_out jsonb := '[]'::jsonb;
begin
  if v_owner is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot confirm memories; ask the user'; end if;

  foreach v_id in array coalesce(p_claim_ids, '{}') loop
    select * into c from claims where id = v_id and owner_id = v_owner;
    if c.id is null or c.status <> 'active' or not public.is_current(c) then
      v_out := v_out || jsonb_build_object('id', v_id, 'ok', false, 'error', 'not a current memory');
      continue;
    end if;
    insert into events (owner_id, actor, client, op, claim_id, reason)
    values (v_owner, 'user', 'app', 'confirm', v_id, p_reason);
    v_out := v_out || jsonb_build_object('id', v_id, 'ok', true, 'last_confirmed', current_date);
  end loop;
  return v_out;
end $$;

-- ---------------------------------------------------------------------------
-- retire_claims: "Retire" = the user retracts a fact. Goes through propose so the retraction
-- has its own typed source and verbatim quote like every other write. Each id is independent.
-- ---------------------------------------------------------------------------

create or replace function public.retire_claims(p_claim_ids uuid[], p_reason text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_owner uuid := auth.uid();
  v_id uuid; t claims; v_line text; v_res jsonb; v_out jsonb := '[]'::jsonb;
begin
  if v_owner is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then
    raise exception 'agents cannot retire memories directly; propose op "retract" instead';
  end if;

  foreach v_id in array coalesce(p_claim_ids, '{}') loop
    begin
      select * into t from claims where id = v_id and owner_id = v_owner and status = 'active';
      if t.id is null then raise exception 'not an active memory'; end if;
      v_line := left('No longer true: ' || t.text, 500);
      v_res := public.propose(
        jsonb_build_object('kind', 'typed', 'title', 'Retired in the app',
                           'body', v_line || coalesce(E'\n\n' || nullif(trim(p_reason), ''), ''),
                           'confidence', 'confirmed', 'sensitivity', t.sensitivity),
        jsonb_build_array(jsonb_build_object('op', 'retract', 'target_id', t.id,
                                             'text', v_line, 'quote', v_line, 'reason', p_reason)),
        'app');
      v_out := v_out || jsonb_build_object('id', v_id, 'ok', true,
                                           'retraction_id', v_res->'claims'->0->>'id');
    exception when others then
      v_out := v_out || jsonb_build_object('id', v_id, 'ok', false, 'error', sqlerrm);
    end;
  end loop;
  return v_out;
end $$;

-- ---------------------------------------------------------------------------
-- Grants
-- ---------------------------------------------------------------------------

revoke execute on function public.last_confirmed(public.claims)     from public, anon;
revoke execute on function public.actor_label(text, text)           from public, anon;
revoke execute on function public.claim_checks(int)                 from public, anon;
revoke execute on function public.home_stats(timestamptz)           from public, anon;
revoke execute on function public.inbox_cards(int)                  from public, anon;
revoke execute on function public.confirm_claims(uuid[], text)      from public, anon;
revoke execute on function public.retire_claims(uuid[], text)       from public, anon;
revoke execute on function public.review(uuid[], text, text)        from public, anon;

grant execute on function public.last_confirmed(public.claims)      to authenticated;
grant execute on function public.actor_label(text, text)            to authenticated;
grant execute on function public.claim_checks(int)                  to authenticated;
grant execute on function public.home_stats(timestamptz)            to authenticated;
grant execute on function public.inbox_cards(int)                   to authenticated;
grant execute on function public.confirm_claims(uuid[], text)       to authenticated;
grant execute on function public.retire_claims(uuid[], text)        to authenticated;
grant execute on function public.review(uuid[], text, text)         to authenticated;
grant select on public.stale_claims to authenticated;
