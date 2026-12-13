-- Accounts for people other than the first user, Delete everything, and abuse limits.
--
-- 1. A new sign-up gets its "me" entity and default settings straight away, so the app's
--    first run has something to stand on.
-- 2. delete_account(): the user's own, irreversible wipe. Every table hangs off auth.users with
--    ON DELETE CASCADE, so removing the auth user removes all of their memories, sources,
--    events, settings and OAuth grants in one statement.
-- 3. Agents get the same sensitivity ceiling on claim_contexts as on the other tables.
-- 4. A small per-user rate limiter the MCP endpoint calls before doing any work.

-- ===== 1. new users =========================================================
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.ensure_self(new.id);
  insert into user_settings (owner_id) values (new.id) on conflict (owner_id) do nothing;
  return new;
end $$;
revoke execute on function public.handle_new_user() from public, anon, authenticated;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ===== 2. Delete everything =================================================
-- Humans only, and only with the exact phrase, so nothing can call it by accident.
create or replace function public.delete_account(p_confirm text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_owner uuid := auth.uid();
  v_counts jsonb;
begin
  if v_owner is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot delete accounts'; end if;
  if p_confirm is distinct from 'delete everything' then
    raise exception 'to delete your account, pass p_confirm = ''delete everything''';
  end if;

  select jsonb_build_object(
           'memories', (select count(*) from claims  where owner_id = v_owner),
           'sources',  (select count(*) from sources where owner_id = v_owner),
           'entities', (select count(*) from entities where owner_id = v_owner))
    into v_counts;

  delete from auth.users where id = v_owner;
  return jsonb_build_object('deleted', true) || v_counts;
end $$;
revoke execute on function public.delete_account(text) from public, anon;
grant  execute on function public.delete_account(text) to authenticated;

-- ===== 3. agent ceiling on project links ====================================
create policy agent_ceiling on public.claim_contexts as restrictive for select to authenticated
  using (not public.caller_is_agent()
         or exists (select 1 from public.claims c where c.id = claim_contexts.claim_id));

-- ===== 4. rate limits =======================================================
create table public.rate_hits (
  owner_id     uuid not null references auth.users(id) on delete cascade,
  bucket       text not null,
  window_start timestamptz not null,
  hits         int not null default 0,
  primary key (owner_id, bucket, window_start)
);
alter table public.rate_hits enable row level security;   -- no policies: only rate_limit_take touches it
revoke all on public.rate_hits from anon, authenticated;

-- Counts one hit for the caller in a fixed window and says whether it is within p_max.
create or replace function public.rate_limit_take(p_bucket text, p_max int, p_window_s int)
returns boolean
language plpgsql security definer set search_path = public as $$
declare
  v_owner uuid := auth.uid();
  v_window timestamptz;
  v_hits int;
begin
  if v_owner is null then raise exception 'not authenticated'; end if;
  if p_bucket is null or p_max is null or p_max < 1 or p_window_s is null or p_window_s < 1 then
    raise exception 'bad rate limit arguments';
  end if;
  v_window := to_timestamp(floor(extract(epoch from now()) / p_window_s) * p_window_s);
  insert into rate_hits as r (owner_id, bucket, window_start, hits)
  values (v_owner, left(p_bucket, 40), v_window, 1)
  on conflict (owner_id, bucket, window_start) do update set hits = r.hits + 1
  returning hits into v_hits;
  -- keep the table small: drop this user's finished windows now and then
  if v_hits = 1 then
    delete from rate_hits where owner_id = v_owner and window_start < now() - interval '1 day';
  end if;
  return v_hits <= p_max;
end $$;
revoke execute on function public.rate_limit_take(text, int, int) from public, anon;
grant  execute on function public.rate_limit_take(text, int, int) to authenticated;
