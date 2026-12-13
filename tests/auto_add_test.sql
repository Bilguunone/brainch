-- Auto-add tests: the setting, agent writes landing directly, sensitivity staying hidden,
-- retracts still waiting, and the "added today" list. Fictional data only (public repo).

\set ON_ERROR_STOP 1
insert into auth.users values ('44444444-4444-4444-4444-444444444444');
insert into auth.oauth_clients values ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'Claude')
  on conflict do nothing;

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

set role authenticated;

-- ===== 1. off by default: agent writes still go to the Inbox ===============
select pg_temp.as_user('44444444-4444-4444-4444-444444444444');
select pg_temp.check((public.get_settings()->>'auto_add')::boolean = false, 'auto-add is off by default');

select pg_temp.as_user('44444444-4444-4444-4444-444444444444', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb');
select pg_temp.check(
  (select public.propose(
     '{"kind":"chat","body":"Juniper runs a pottery studio.","confidence":"confirmed","sensitivity":"normal"}',
     '[{"entity":{"name":"Juniper","kind":"person"},"predicate":"trait","value":"runs a pottery studio","text":"Juniper runs a pottery studio.","quote":"Juniper runs a pottery studio."}]',
     'mcp')->>'routed') = 'inbox',
  'with auto-add off, an agent write is routed to the Inbox');

-- ===== 2. only the user can change it ======================================
select pg_temp.expect_error($$select public.set_auto_add(true)$$, '%agents cannot change settings%');
select pg_temp.expect_error($$select public.get_settings()$$, '%agents cannot read settings%');
select pg_temp.expect_error($$insert into user_settings values ('44444444-4444-4444-4444-444444444444', true)$$, '%permission denied%');

select pg_temp.as_user('44444444-4444-4444-4444-444444444444');
select pg_temp.check((public.set_auto_add(true)->>'auto_add')::boolean, 'the user turns auto-add on');
select pg_temp.check((select auto_add from user_settings), 'the setting is stored and readable by its owner');

-- ===== 3. on: normal facts land shared, sensitive ones land hidden =========
select pg_temp.as_user('44444444-4444-4444-4444-444444444444', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb');
create temp table r1 as select public.propose(
  '{"kind":"chat","body":"I play the cello on weekends. My knee has been sore after runs.","confidence":"confirmed","sensitivity":"health"}',
  '[{"entity":"me","predicate":"skill","value":"cello","text":"I play the cello on weekends.","quote":"I play the cello on weekends."},
    {"entity":"me","predicate":"health_note","value":"sore knee after runs","text":"My knee has been sore after runs.","quote":"My knee has been sore after runs."}]',
  'mcp') as res;
grant select on r1 to authenticated;

select pg_temp.check((select res->>'routed' = 'landed' from r1), 'with auto-add on, the agent write lands');
select pg_temp.check((select bool_and(c->>'status' = 'active') from r1, jsonb_array_elements(res->'claims') c),
  'every claim reports active');

reset role;
select pg_temp.check(
  (select count(*) = 2 from claims where owner_id = '44444444-4444-4444-4444-444444444444' and status = 'active'
      and sensitivity = 'health'),
  'the source is health, so both claims stay health: auto-add never lowers sensitivity');
select pg_temp.check(
  (select count(*) = 2 from events where owner_id = '44444444-4444-4444-4444-444444444444' and op = 'accept'
      and client = 'auto-add' and actor = 'agent:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'),
  'each landing is an accept event by the agent, marked auto-add');
set role authenticated;

select pg_temp.check(
  (select count(*) = 0 from public.search_claims('cello knee', null, null, 10)),
  'the agent cannot read back the health memories it just added');

create temp table r2 as select public.propose(
  '{"kind":"chat","body":"I am reading a book about lighthouses.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":"me","predicate":"reading","value":{"name":"Lighthouse book","kind":"thing"},"text":"I am reading a book about lighthouses.","quote":"I am reading a book about lighthouses."}]',
  'mcp') as res;
grant select on r2 to authenticated;
select pg_temp.check((select (res->'claims'->0->>'status') = 'active' from r2), 'a normal memory lands');
select pg_temp.check((select count(*) >= 1 from public.search_claims('lighthouses', null, null, 10)),
  'and it is shared: the agent can find it');

-- ===== 4. retracts still wait for the user =================================
create temp table r3 as select public.propose(
  '{"kind":"chat","body":"Actually I stopped reading the lighthouse book.","confidence":"confirmed","sensitivity":"normal"}',
  jsonb_build_array(jsonb_build_object('op','retract','target_id',(select res->'claims'->0->>'id' from r2),
    'text','Stopped reading the lighthouse book.','quote','I stopped reading the lighthouse book.')),
  'mcp') as res;
grant select on r3 to authenticated;
select pg_temp.check((select res->>'routed' = 'inbox' and res->'claims'->0->>'status' = 'pending' from r3),
  'an agent retract stays in the Inbox even with auto-add on');

-- ===== 5. a write that can't apply stays pending instead of failing ========
-- Two pending agent asserts for the same single-value slot: the first lands, the second waits.
create temp table r4 as select public.propose(
  '{"kind":"chat","body":"I live in Fern Hollow. Or maybe Moss Bay.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":"me","predicate":"lives_in","value":{"name":"Fern Hollow","kind":"place"},"text":"I live in Fern Hollow.","quote":"I live in Fern Hollow."},
    {"entity":"me","predicate":"lives_in","value":{"name":"Moss Bay","kind":"place"},"text":"I live in Moss Bay.","quote":"Or maybe Moss Bay."}]',
  'mcp') as res;
grant select on r4 to authenticated;
select pg_temp.check((select res->>'routed' = 'mixed' from r4), 'a call that half lands says mixed');
select pg_temp.check(
  (select array_agg(c->>'status' order by c->>'text') = array['active','pending'] from r4, jsonb_array_elements(res->'claims') c),
  'the first value lands and the conflicting one waits in the Inbox');

-- ===== 6. the app's "added today" list, and undo ===========================
select pg_temp.as_user('44444444-4444-4444-4444-444444444444');
select pg_temp.check((public.auto_added()->>'count')::int = 4, 'auto_added counts what landed today');
select pg_temp.check(
  (select count(*) = 3 from jsonb_array_elements(public.auto_added()->'items') i where (i->>'shared')::boolean = false),
  'the two health memories and lives_in (private by default) are listed as not shared');
select pg_temp.check(
  (select bool_and(i->>'writer' = 'Claude') from jsonb_array_elements(public.auto_added()->'items') i),
  'items name the agent that wrote them');
select pg_temp.check((public.auto_added(now() + interval '1 minute')->>'count')::int = 0, 'p_since filters by time');

select pg_temp.check(
  (select bool_and((x->>'ok')::boolean) from jsonb_array_elements(public.retire_claims(
     (select array_agg((i->>'id')::uuid) from jsonb_array_elements(public.auto_added()->'items') i
       where i->>'predicate' = 'skill'))) x),
  'undo: the user retires an auto-added memory');
select pg_temp.check(
  (select i->>'status' = 'retracted' from jsonb_array_elements(public.auto_added()->'items') i where i->>'predicate' = 'skill'),
  'the list shows it as retracted');

-- the user's own writes are unaffected
select pg_temp.check(
  (select public.propose('{"body":"I like rye bread.","confidence":"confirmed","sensitivity":"normal"}',
     '[{"entity":"me","predicate":"prefers","value":"rye bread","text":"I like rye bread.","quote":"I like rye bread."}]',
     'app')->>'routed') = 'landed',
  'user writes still land directly');

-- and switching it off sends agents back to the Inbox
select public.set_auto_add(false);
select pg_temp.as_user('44444444-4444-4444-4444-444444444444', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb');
select pg_temp.check(
  (select public.propose('{"kind":"chat","body":"Juniper also teaches glazing.","confidence":"confirmed","sensitivity":"normal"}',
     '[{"entity":{"name":"Juniper","kind":"person"},"predicate":"trait","value":"teaches glazing","text":"Juniper also teaches glazing.","quote":"Juniper also teaches glazing."}]',
     'mcp')->>'routed') = 'inbox',
  'turned off, agent writes go back to the Inbox');

reset role;
