-- Auto-add: an opt-in per-user setting (off by default) that lets agent writes land without the Inbox.
--
-- When it's on, an agent's `assert` and `supersede` ops are kept right away, as if the user had
-- pressed Keep. Nothing else about the write changes:
--   * sensitivity is still classified per claim and can never drop below the source's, so anything
--     health, financial, intimate or private lands hidden from agents (the agent ceiling is
--     `normal` only). Normal memories are the shared ones.
--   * `retract` ops from agents still wait in the Inbox: removing a memory stays a human decision.
--   * an op that can't be applied (duplicate, slot taken meanwhile) stays pending instead of
--     failing the whole call.
-- Every auto-landed claim gets an `accept` event with client 'auto-add', which is what
-- `auto_added()` reads for the app's "added today" line, and the user can undo with retire_claims.

create table public.user_settings (
  owner_id   uuid primary key references auth.users(id) on delete cascade,
  auto_add   boolean not null default false,
  updated_at timestamptz not null default now()
);
alter table public.user_settings enable row level security;
-- read-only for the owner; writes go through set_auto_add so agents can never flip it
create policy user_settings_read on public.user_settings for select
  using (owner_id = auth.uid() and not public.caller_is_agent());
revoke insert, update, delete on public.user_settings from anon, authenticated;

create or replace function public.auto_add_on(p_owner uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select auto_add from user_settings where owner_id = p_owner), false)
$$;

create or replace function public.get_settings() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot read settings'; end if;
  return jsonb_build_object('auto_add', public.auto_add_on(auth.uid()));
end $$;

create or replace function public.set_auto_add(p_on boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot change settings'; end if;
  if p_on is null then raise exception 'p_on must be true or false'; end if;
  insert into user_settings (owner_id, auto_add) values (auth.uid(), p_on)
  on conflict (owner_id) do update set auto_add = excluded.auto_add, updated_at = now();
  return public.get_settings();
end $$;

-- The original write door becomes the inner step; `propose` wraps it and, for an agent whose
-- user has Auto-add on, keeps what it can. Rename keeps the body untouched.
alter function public.propose(jsonb, jsonb, text) rename to propose_inner;
revoke execute on function public.propose_inner(jsonb, jsonb, text) from public, anon, authenticated;

create or replace function public.propose(p_source jsonb, p_ops jsonb, p_client text default null)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_res jsonb;
  v_actor text;
  v_claims jsonb := '[]'::jsonb;
  c jsonb;
  v_status text;
  v_landed int := 0;
  v_waiting int := 0;
begin
  v_res := public.propose_inner(p_source, p_ops, p_client);
  if not public.caller_is_agent() or not public.auto_add_on(auth.uid()) then
    return v_res;
  end if;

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

-- What Auto-add kept since a moment (default: start of today, UTC), newest first, for the app's
-- "N added today" line with undo (retire_claims on the ids).
create or replace function public.auto_added(p_since timestamptz default null, p_limit int default 100)
returns jsonb
language sql stable security invoker set search_path = public as $$
  with e as (
    select ev.claim_id, ev.actor, ev.at
      from events ev
     where ev.owner_id = auth.uid() and ev.op = 'accept' and ev.client = 'auto-add'
       and ev.at >= coalesce(p_since, date_trunc('day', now()))
  )
  select jsonb_build_object(
    'since', coalesce(p_since, date_trunc('day', now())),
    'count', (select count(*) from e),
    'items', coalesce((
      select jsonb_agg(x order by x->>'at' desc)
        from (select jsonb_build_object(
                       'id', c.id, 'op', c.op, 'predicate', c.predicate, 'text', c.text,
                       'entity', jsonb_build_object('id', en.id, 'name', en.name),
                       'sensitivity', c.sensitivity, 'status', c.status,
                       'shared', c.sensitivity = 'normal',
                       'writer', public.actor_label(e.actor, null), 'at', e.at) as x
                from e join claims c on c.id = e.claim_id
                join entities en on en.id = c.entity_id
               order by e.at desc
               limit least(greatest(coalesce(p_limit, 100), 1), 500)) s), '[]'::jsonb))
$$;

revoke execute on function public.auto_add_on(uuid)                    from public, anon, authenticated;
revoke execute on function public.get_settings()                       from public, anon;
revoke execute on function public.set_auto_add(boolean)                from public, anon;
revoke execute on function public.propose(jsonb, jsonb, text)          from public, anon;
revoke execute on function public.auto_added(timestamptz, int)         from public, anon;
grant  execute on function public.get_settings()                       to authenticated;
grant  execute on function public.set_auto_add(boolean)                to authenticated;
grant  execute on function public.propose(jsonb, jsonb, text)          to authenticated;
grant  execute on function public.auto_added(timestamptz, int)         to authenticated;
grant  select on public.user_settings to authenticated;
