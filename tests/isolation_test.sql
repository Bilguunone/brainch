-- Security pass: two users and an agent. Nothing of one user's is readable or writable by
-- another through any table or rpc, agents stay under the sensitivity ceiling, sign-up seeds an
-- account, Delete everything wipes only the caller, and the rate limiter counts per user.
-- Fictional data only (public repo).

\set ON_ERROR_STOP 1

create function pg_temp.expect_error(p_sql text, p_pattern text) returns void language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    if sqlerrm not ilike p_pattern then
      raise exception 'expected error like "%", got "%"', p_pattern, sqlerrm;
    end if;
    return;
  end;
  raise exception 'expected error like "%", but the call succeeded', p_pattern;
end $$;

create function pg_temp.check(p_ok boolean, p_what text) returns void language plpgsql as $$
begin
  if not coalesce(p_ok, false) then raise exception 'FAILED: %', p_what; end if;
  raise notice 'ok: %', p_what;
end $$;

create function pg_temp.as_user(p_sub text, p_client text default null) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    jsonb_build_object('sub', p_sub, 'role', 'authenticated', 'client_id', p_client)::text, false);
end $$;

-- ===== 1. sign-up seeds the account ========================================
insert into auth.users values ('55555555-5555-5555-5555-555555555555'), ('66666666-6666-6666-6666-666666666666');
insert into auth.oauth_clients values ('cccccccc-cccc-cccc-cccc-cccccccccccc', 'Claude') on conflict do nothing;

select pg_temp.check((select count(*) = 2 from entities where kind = 'self'
                        and owner_id in ('55555555-5555-5555-5555-555555555555', '66666666-6666-6666-6666-666666666666')),
  'each new user gets a "me" entity');
select pg_temp.check((select count(*) = 2 from user_settings
                       where owner_id in ('55555555-5555-5555-5555-555555555555', '66666666-6666-6666-6666-666666666666')
                         and auto_add = false),
  'each new user gets default settings, Auto-add off');

-- ===== 2. user A writes shared, private and pending memories ===============
set role authenticated;
select pg_temp.as_user('55555555-5555-5555-5555-555555555555');
select public.propose('{"body":"Ash plays the oboe.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":{"name":"Ash","kind":"person"},"predicate":"trait","value":"plays the oboe","text":"Ash plays the oboe.","quote":"Ash plays the oboe."}]', 'app');
select public.propose('{"body":"My savings are in a credit union.","confidence":"confirmed","sensitivity":"financial"}',
  '[{"entity":"me","predicate":"money_note","value":"savings in a credit union","text":"My savings are in a credit union.","quote":"My savings are in a credit union."}]', 'app');
select public.propose('{"body":"Project Tern is a bird-watching log.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":{"name":"Tern","kind":"project"},"predicate":"status","value":"active","text":"Tern is active.","quote":"Project Tern is a bird-watching log."}]', 'app');

select pg_temp.as_user('55555555-5555-5555-5555-555555555555', 'cccccccc-cccc-cccc-cccc-cccccccccccc');
select public.propose('{"kind":"chat","body":"Ash also sings.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":{"name":"Ash","kind":"person"},"predicate":"trait","value":"sings","text":"Ash also sings.","quote":"Ash also sings."}]', 'mcp');

reset role;
create temp table a_ids as
select (select id from claims where owner_id = '55555555-5555-5555-5555-555555555555' and predicate = 'trait' and status = 'active') as shared_claim,
       (select id from claims where owner_id = '55555555-5555-5555-5555-555555555555' and predicate = 'money_note') as private_claim,
       (select id from claims where owner_id = '55555555-5555-5555-5555-555555555555' and status = 'pending') as pending_claim,
       (select id from entities where owner_id = '55555555-5555-5555-5555-555555555555' and name = 'Ash') as ash,
       (select id from entities where owner_id = '55555555-5555-5555-5555-555555555555' and name = 'Tern') as tern,
       (select id from sources where owner_id = '55555555-5555-5555-5555-555555555555' limit 1) as a_source;
-- link the shared claim to the project so claim_contexts has a row
insert into claim_contexts (claim_id, project_id, owner_id, added_by)
select shared_claim, tern, '55555555-5555-5555-5555-555555555555', 'user' from a_ids;
insert into claim_contexts (claim_id, project_id, owner_id, added_by)
select private_claim, tern, '55555555-5555-5555-5555-555555555555', 'user' from a_ids;
grant select on a_ids to authenticated;
set role authenticated;

-- ===== 3. user B sees nothing of A's, through any table ====================
select pg_temp.as_user('66666666-6666-6666-6666-666666666666');
select pg_temp.check((select count(*) = 0 from claims where owner_id <> auth.uid()), 'B reads none of A''s claims');
select pg_temp.check((select count(*) = 0 from sources where owner_id <> auth.uid()), 'B reads none of A''s sources');
select pg_temp.check((select count(*) = 0 from entities where owner_id <> auth.uid()), 'B reads none of A''s entities');
select pg_temp.check((select count(*) = 0 from events where owner_id <> auth.uid()), 'B reads none of A''s events');
select pg_temp.check((select count(*) = 0 from claim_contexts where owner_id <> auth.uid()), 'B reads none of A''s project links');
select pg_temp.check((select count(*) = 0 from summaries where owner_id <> auth.uid()), 'B reads none of A''s summaries');
select pg_temp.check((select count(*) = 0 from user_settings where owner_id <> auth.uid()), 'B reads none of A''s settings');
select pg_temp.check((select count(*) = 0 from stale_claims), 'B sees none of A''s stale claims');
select pg_temp.check((select count(*) = 0 from slot_conflicts), 'B sees none of A''s conflicts');
select pg_temp.expect_error($$select * from rate_hits$$, '%permission denied%');

-- ===== 4. ... or through any rpc ===========================================
select pg_temp.check((select count(*) = 0 from public.search_claims('oboe savings Tern', null, null, 50)), 'search finds nothing of A''s');
select pg_temp.check((select count(*) = 0 from public.claims_as_of((select ash from a_ids), current_date)), 'claims_as_of shows nothing of A''s');
select pg_temp.check((select h->'versions' = 'null'::jsonb or h->'versions' is null from (select public.claim_history((select shared_claim from a_ids)) as h) x), 'claim_history shows nothing of A''s');
select pg_temp.check(public.line_summary((select ash from a_ids)) is null or public.line_summary((select ash from a_ids)) not ilike '%oboe%',
  'line_summary leaks nothing of A''s');
select pg_temp.check(public.get_entity((select ash from a_ids)::text, 'full')->>'found' = 'false', 'get_entity by A''s id finds nothing');
select pg_temp.check(public.get_entity('Ash', 'full')->>'found' = 'false', 'get_entity by A''s name finds nothing');
select pg_temp.check((public.home_stats()->'visibility'->>'total')::int = 0
                     and (public.home_stats()->'inbox'->>'pending')::int = 0, 'home_stats counts nothing of A''s');
select pg_temp.check(jsonb_array_length(public.inbox_cards()) = 0, 'inbox_cards shows nothing of A''s');
select pg_temp.check((select count(*) = 0 from public.claim_checks()), 'claim_checks shows nothing of A''s');
select pg_temp.check((public.auto_added(now() - interval '1 day')->>'count')::int = 0, 'auto_added shows nothing of A''s');

select pg_temp.check(
  (select not coalesce(bool_or((r->>'ok')::boolean), false) from jsonb_array_elements(public.review(array[(select pending_claim from a_ids)], 'keep')) r),
  'B cannot keep A''s Inbox item');
select pg_temp.check(
  (select not coalesce(bool_or((r->>'ok')::boolean), false) from jsonb_array_elements(public.confirm_claims(array[(select shared_claim from a_ids)])) r),
  'B cannot confirm A''s memory');
select pg_temp.check(
  (select not coalesce(bool_or((r->>'ok')::boolean), false) from jsonb_array_elements(public.retire_claims(array[(select shared_claim from a_ids)])) r),
  'B cannot retire A''s memory');
select pg_temp.check(
  public.set_embeddings(jsonb_build_array(jsonb_build_object('id', (select shared_claim from a_ids),
    'embedding', (select '[' || string_agg('0', ',') || ']' from generate_series(1, 384))))) = 0,
  'B cannot write embeddings onto A''s claims');
select pg_temp.expect_error(
  format($$select public.propose('{"body":"Ash plays the tuba.","confidence":"confirmed","sensitivity":"normal"}',
     '[{"op":"supersede","target_id":"%s","entity":"me","predicate":"trait","value":"plays the tuba","text":"Ash plays the tuba.","quote":"Ash plays the tuba."}]', 'app')$$,
     (select shared_claim from a_ids)),
  '%target%');
select pg_temp.expect_error(
  format($$select public.propose('{"body":"Ash plays the tuba.","confidence":"confirmed","sensitivity":"normal"}',
     '[{"entity":{"id":"%s"},"predicate":"trait","value":"plays the tuba","text":"Ash plays the tuba.","quote":"Ash plays the tuba."}]', 'app')$$,
     (select ash from a_ids)),
  '%');
select pg_temp.check((select count(*) = 0 from entities where owner_id = auth.uid() and name = 'Ash'),
  'B cannot attach a memory to A''s entity by id');

-- direct writes are closed for everyone
select pg_temp.expect_error($$update claims set text = 'x'$$, '%');
select pg_temp.expect_error($$insert into user_settings values ('66666666-6666-6666-6666-666666666666', true)$$, '%permission denied%');
select pg_temp.expect_error($$select public.apply_claim((select pending_claim from a_ids), 'user', 'app')$$, '%permission denied%');
select pg_temp.expect_error($$select public.propose_inner('{}', '[]', 'app')$$, '%permission denied%');
select pg_temp.expect_error($$select public.ensure_self('66666666-6666-6666-6666-666666666666')$$, '%permission denied%');

reset role;
select pg_temp.check((select status = 'pending' from claims where id = (select pending_claim from a_ids)), 'A''s Inbox item is untouched');
select pg_temp.check((select text = 'Ash plays the oboe.' from claims where id = (select shared_claim from a_ids)), 'A''s memory is untouched');
set role authenticated;

-- ===== 5. A's agent stays under the ceiling ================================
select pg_temp.as_user('55555555-5555-5555-5555-555555555555', 'cccccccc-cccc-cccc-cccc-cccccccccccc');
select pg_temp.check((select count(*) = 0 from claims where sensitivity <> 'normal'), 'agent reads no private claims');
select pg_temp.check((select count(*) = 0 from sources where sensitivity <> 'normal'), 'agent reads no private sources');
select pg_temp.check((select count(*) = 0 from claim_contexts where claim_id = (select private_claim from a_ids)),
  'agent cannot see that a private memory is linked to a project');
select pg_temp.check((select count(*) = 1 from claim_contexts), 'agent still sees the shared project link');
select pg_temp.check((select count(*) = 0 from events e where e.claim_id = (select private_claim from a_ids)),
  'agent reads no events about private memories');
select pg_temp.check((select count(*) = 0 from public.search_claims('savings credit union', null, null, 50)),
  'agent search finds no private memory');
select pg_temp.check((select count(*) = 0 from user_settings), 'agent cannot read settings');
select pg_temp.expect_error($$select public.delete_account('delete everything')$$, '%agents cannot delete accounts%');
select pg_temp.expect_error($$select public.set_auto_add(true)$$, '%agents cannot%');

-- ===== 6. rate limits are per user =========================================
select pg_temp.as_user('55555555-5555-5555-5555-555555555555');
select pg_temp.check(public.rate_limit_take('test', 2, 3600) and public.rate_limit_take('test', 2, 3600)
                     and not public.rate_limit_take('test', 2, 3600), 'the third hit over a limit of 2 is refused');
select pg_temp.as_user('66666666-6666-6666-6666-666666666666');
select pg_temp.check(public.rate_limit_take('test', 2, 3600), 'another user has their own count');
select pg_temp.expect_error($$select public.rate_limit_take('test', 0, 60)$$, '%bad rate limit%');

-- ===== 7. Delete everything removes only the caller ========================
select pg_temp.as_user('66666666-6666-6666-6666-666666666666');
select public.propose('{"body":"I keep bees.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":"me","predicate":"note","value":"keeps bees","text":"I keep bees.","quote":"I keep bees."}]', 'app');
select public.set_auto_add(true);
select pg_temp.expect_error($$select public.delete_account('yes')$$, '%delete everything%');
select pg_temp.expect_error($$select public.delete_account(null)$$, '%delete everything%');
select pg_temp.check((public.delete_account('delete everything')->>'deleted')::boolean, 'B deletes their account');

reset role;
select pg_temp.check(not exists (select 1 from auth.users where id = '66666666-6666-6666-6666-666666666666'), 'B''s auth user is gone');
select pg_temp.check(
  (select count(*) = 0 from (
     select owner_id from claims union all select owner_id from sources union all select owner_id from entities
     union all select owner_id from events union all select owner_id from user_settings union all select owner_id from rate_hits
     union all select owner_id from claim_contexts union all select owner_id from summaries) x
   where owner_id = '66666666-6666-6666-6666-666666666666'),
  'every row of B''s is gone');
select pg_temp.check((select count(*) >= 4 from claims where owner_id = '55555555-5555-5555-5555-555555555555'), 'A''s memories are untouched');

-- A can delete too, even with superseded and retracted history in place
set role authenticated;
select pg_temp.as_user('55555555-5555-5555-5555-555555555555');
select public.retire_claims(array[(select shared_claim from a_ids)]);
select pg_temp.check((public.delete_account('delete everything')->>'deleted')::boolean, 'an account with history deletes cleanly');
reset role;
select pg_temp.check((select count(*) = 0 from claims where owner_id = '55555555-5555-5555-5555-555555555555'), 'A''s rows are gone too');
