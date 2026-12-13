-- Engine behaviour tests. Fictional data only (this repo is public).
-- Runs as: postgres sets up users, then switches to the `authenticated` role with fake JWT claims.

\set ON_ERROR_STOP 1
insert into auth.users values ('11111111-1111-1111-1111-111111111111'), ('22222222-2222-2222-2222-222222222222');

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

-- ===== 1. the user's own writes land directly ===============================
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');

select pg_temp.check(
  (select public.propose(
     '{"kind":"typed","body":"I started building Lantern in April. Mira gives brutally honest feedback on my sketches.","confidence":"confirmed","sensitivity":"normal"}',
     '[{"entity":{"name":"Lantern","kind":"project"},"predicate":"status","value":"active","text":"Lantern is active.","quote":"I started building Lantern in April."},
       {"entity":{"name":"Mira","kind":"person"},"predicate":"trait","value":"gives brutally honest feedback","text":"Mira gives brutally honest feedback on sketches.","quote":"Mira gives brutally honest feedback on my sketches.","projects":["Lantern"]}]',
     'app') ->> 'routed') = 'landed',
  'user write is routed straight to landed');

select pg_temp.check((select count(*) = 2 from claims where status = 'active'), 'two active claims');

-- ===== 2. agent writes go to the Inbox, and agents can't approve them =======
select pg_temp.as_user('11111111-1111-1111-1111-111111111111', 'claude-ai-client');

select pg_temp.check(
  (select public.propose(
     '{"kind":"chat","body":"Honestly I moved to Tokyo last month, still unpacking.","confidence":"confirmed","sensitivity":"private"}',
     '[{"entity":"me","predicate":"lives_in","value":{"name":"Tokyo","kind":"place"},"text":"I live in Tokyo.","quote":"I moved to Tokyo last month","valid_from":"2026-11-01"}]',
     'claude.ai') ->> 'routed') = 'inbox',
  'agent write is routed to the inbox');

select pg_temp.expect_error(
  $q$ select public.review((select array_agg(id) from claims where status = 'pending'), 'keep') $q$,
  '%agents cannot review%');

-- the agent ceiling: an OAuth client can't even see the private pending claim it just wrote
select pg_temp.check((select count(*) = 0 from claims where sensitivity <> 'normal'), 'agent cannot read private rows');

-- ===== 3. grounding + monotonic safety, all-or-nothing ======================
select pg_temp.expect_error($q$
  select public.propose('{"body":"I like tea.","confidence":"confirmed","sensitivity":"normal"}',
    '[{"entity":"me","predicate":"prefers","value":"tea","text":"I like tea.","quote":"I like tea."},
      {"entity":"me","predicate":"prefers","value":"coffee","text":"I like coffee.","quote":"I love coffee."}]')
$q$, '%quote does not appear verbatim%');

select pg_temp.expect_error($q$
  select public.propose('{"body":"Maybe I like jazz?","confidence":"uncertain","sensitivity":"normal"}',
    '[{"entity":"me","predicate":"prefers","value":"jazz","text":"I like jazz.","quote":"Maybe I like jazz?","confidence":"confirmed"}]')
$q$, '%stronger than the source%');

select pg_temp.expect_error($q$
  select public.propose('{"body":"My knee hurts after runs.","confidence":"confirmed","sensitivity":"health"}',
    '[{"entity":"me","predicate":"note","value":"knee hurts","text":"My knee hurts after runs.","quote":"My knee hurts after runs.","sensitivity":"normal"}]')
$q$, '%downgrade%');

select pg_temp.expect_error($q$
  select public.propose('{"body":"The weather was nice.","confidence":"confirmed","sensitivity":"normal"}',
    '[{"entity":"me","predicate":"prefers","value":"cats","text":"I prefer cats over dogs.","quote":"The weather was nice."}]')
$q$, '%shares no real word%');

select pg_temp.expect_error($q$
  select public.propose('{"body":"x"}', '[{"entity":"me","predicate":"prefers","value":"x","text":"x","quote":"x"}]')
$q$, '%must classify the source%');

select pg_temp.expect_error($q$
  select public.propose('{"body":"I love vibes.","confidence":"confirmed","sensitivity":"normal"}',
    '[{"entity":"me","predicate":"loves_kinda","value":"vibes","text":"I love vibes.","quote":"I love vibes."}]')
$q$, '%unknown predicate%');


-- ===== 4. the human keeps the Tokyo card ====================================
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
select pg_temp.check((select count(*) = 2 from sources), 'failed proposals left no sources behind');
select pg_temp.check(
  (select count(*) = 1 from claims where status = 'pending' and actor = 'agent:claude-ai-client'),
  'agent claim is pending with agent provenance');

select pg_temp.check(
  (select bool_and((r->>'ok')::boolean)
     from jsonb_array_elements(public.review((select array_agg(id) from claims where status = 'pending'), 'keep')) r),
  'user keeps the inbox card');
select pg_temp.check(
  (select count(*) = 1 from claims where predicate = 'lives_in' and status = 'active' and sensitivity = 'private'),
  'lives_in is active and kept private (predicate minimum)');

-- ===== 5. slot conflicts force a supersede ==================================
select pg_temp.expect_error($q$
  select public.propose('{"body":"I live in Ulaanbaatar.","confidence":"confirmed","sensitivity":"private"}',
    '[{"entity":"me","predicate":"lives_in","value":{"name":"Ulaanbaatar","kind":"place"},"text":"I live in Ulaanbaatar.","quote":"I live in Ulaanbaatar."}]')
$q$, '%slot_conflict%');

select public.propose('{"body":"I moved back to Ulaanbaatar today.","confidence":"confirmed","sensitivity":"private"}',
  jsonb_build_array(jsonb_build_object(
    'op','supersede','target_id',(select id from claims where predicate = 'lives_in' and status = 'active'),
    'predicate','lives_in','value',jsonb_build_object('name','Ulaanbaatar','kind','place'),
    'text','I live in Ulaanbaatar.','quote','I moved back to Ulaanbaatar today.','valid_from','2026-12-10')));

select pg_temp.check(
  (select count(*) = 1 from claims where predicate = 'lives_in' and status = 'superseded' and valid_to = '2026-12-10'),
  'old address is superseded, closed on the new valid_from');
select pg_temp.check(
  (select jsonb_array_length(public.claim_history((select id from claims where predicate='lives_in' and status='active'))->'versions') = 2),
  'history shows both versions in one lineage');
select pg_temp.check(
  (select count(*) = 1 from public.claims_as_of((select id from entities where kind='self'), '2026-11-15') where predicate = 'lives_in'
     and value_entity_id = (select id from entities where name = 'Tokyo')),
  'as-of query: in mid-November I lived in Tokyo');

-- ===== 6. retract ===========================================================
select public.propose('{"body":"Mira and I stopped talking about sketches, she is not giving feedback anymore.","confidence":"confirmed","sensitivity":"normal"}',
  jsonb_build_array(jsonb_build_object(
    'op','retract','target_id',(select id from claims where predicate = 'trait' and status = 'active'),
    'quote','she is not giving feedback anymore','text','Mira is no longer giving feedback.')));
select pg_temp.check((select count(*) = 0 from claims where predicate = 'trait' and status = 'active'), 'retracted trait is no longer current');

-- ===== 7. search: FTS, entity names, Cyrillic, projects =====================
select public.propose('{"body":"Төгөлдөр хуур тоглох дуртай. Naraa taught me the piano basics.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":"me","predicate":"prefers","value":"төгөлдөр хуур","text":"Төгөлдөр хуур тоглох дуртай.","quote":"Төгөлдөр хуур тоглох дуртай."},
    {"entity":{"name":"Naraa","kind":"person"},"predicate":"trait","value":"taught me piano basics","text":"Naraa taught me the piano basics.","quote":"Naraa taught me the piano basics."}]');

select public.propose('{"body":"For Lantern we decided to use Supabase for the backend.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":"Lantern","predicate":"decided","value":"use Supabase for the backend","text":"Lantern uses Supabase for the backend.","quote":"we decided to use Supabase for the backend"}]');

select pg_temp.check((select count(*) >= 1 from public.search_claims('хуур') where text like 'Төгөлдөр%'), 'Cyrillic full-text search works');
select pg_temp.check((select bool_or(entity_name = 'Naraa') from public.search_claims('who is Naraa')), 'entity name in the query pulls that entity''s facts');
select pg_temp.check((select count(*) = 0 from public.search_claims('Naraa', null,
                        (select id from entities where name = 'Lantern'))), 'project scope excludes unrelated facts');
select pg_temp.check((select bool_or(text like '%Supabase%') from public.search_claims('backend', null,
                        (select id from entities where name = 'Lantern'))), 'project scope includes project facts');

-- short words: "AI" or "UI" must match by keyword alone (no embedding), filler words must not
select public.propose('{"body":"I use AI to draft documents.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":"me","predicate":"note","value":"uses AI to draft documents","text":"I use AI to draft documents.","quote":"I use AI to draft documents."}]');
select pg_temp.check((select bool_or(text = 'I use AI to draft documents.') from public.search_claims('AI')),
  'two-letter words like AI match by keyword');
select pg_temp.check((select count(*) = 0 from public.search_claims('is it to me')),
  'a query of only filler words matches nothing');

-- semantic leg: a claim whose embedding matches the query vector is found with zero shared words
select public.propose('{"body":"Saraa always calls out the dodge when I hide behind ten directions.","confidence":"confirmed","sensitivity":"normal"}',
  jsonb_build_array(jsonb_build_object('entity', jsonb_build_object('name','Saraa','kind','person'),
    'predicate','trait','value','calls out the dodge','text','Saraa calls out the dodge.',
    'quote','Saraa always calls out the dodge',
    'embedding', (select jsonb_agg(case when g = 1 then 1.0 else 0.0 end) from generate_series(1,384) g))));
select pg_temp.check(
  (select bool_or(entity_name = 'Saraa') from public.search_claims('honest feedback giver',
     (select '[' || string_agg(case when g = 1 then '0.9' else '0.01' end, ',') || ']' from generate_series(1,384) g))),
  'vector leg finds a fact with no shared words');

-- ===== 8. get_entity tiers ==================================================
select pg_temp.check((select public.get_entity('Lantern','line') ->> 'line') like 'Lantern: project, active%', 'line summary is a live template');
select pg_temp.check((select jsonb_array_length(public.get_entity('Lantern','full') -> 'claims') = 2), 'full depth returns current project facts');
select pg_temp.check((select (public.get_entity('nobody','brief') ->> 'found')::boolean = false), 'unknown entity is not found');

-- ===== 8b. review fixes: sensitivity propagation + future-dated corrections ==
select public.propose('{"body":"Doctor said my iron is low. Bataa is my cousin.","confidence":"confirmed"}',
  '[{"entity":"me","predicate":"health_note","value":"low iron","text":"My iron is low.","quote":"Doctor said my iron is low."},
    {"entity":"me","predicate":"relationship","value":{"name":"Bataa","kind":"person"},"text":"Bataa is my cousin.","quote":"Bataa is my cousin."}]');
select pg_temp.check((select sensitivity = 'health' from sources where body like 'Doctor said%'),
  'source is raised to its most sensitive claim');
select pg_temp.check((select sensitivity = 'private' from entities where name = 'Bataa'),
  'entity first introduced by a private claim is private');

select public.propose(format('{"body":"Lantern goes on pause from %s.","confidence":"confirmed","sensitivity":"normal"}', current_date + 10)::jsonb,
  jsonb_build_array(jsonb_build_object('op','supersede',
    'target_id',(select id from claims where predicate = 'status' and status = 'active'),
    'predicate','status','value','paused','text','Lantern is paused.','quote','Lantern goes on pause',
    'valid_from', (current_date + 10)::text)));
select pg_temp.check((select public.get_entity('Lantern','line') ->> 'line') like 'Lantern: project, active%',
  'a future-dated correction keeps the old value current until it starts');
select pg_temp.check((select count(*) = 1 from public.claims_as_of((select id from entities where name='Lantern'), current_date + 11)
                       where predicate = 'status' and value_enum = 'paused'),
  'and the new value is current once it starts');

-- ===== 9. agents see only normal claims in search ===========================
select pg_temp.as_user('11111111-1111-1111-1111-111111111111', 'claude-ai-client');
select pg_temp.check((select count(*) = 0 from public.search_claims('Ulaanbaatar')), 'agent search hides private address');
select pg_temp.check((select (public.get_entity('Bataa','line') ->> 'found')::boolean = false), 'agent cannot see the private entity');
select pg_temp.check((select count(*) = 0 from sources where body like 'Doctor said%'), 'agent cannot read the raised source');
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
select pg_temp.check((select count(*) >= 1 from public.search_claims('Ulaanbaatar')), 'user search shows private address');

-- ===== 10. tenants are isolated =============================================
select pg_temp.as_user('22222222-2222-2222-2222-222222222222');
select pg_temp.check((select count(*) = 0 from claims), 'another user sees nothing');
select pg_temp.check((select count(*) = 0 from public.search_claims('Lantern')), 'another user''s search finds nothing');

-- ===== 11. no direct writes around the engine ===============================
select pg_temp.expect_error($q$ insert into claims (owner_id) values ('22222222-2222-2222-2222-222222222222') $q$, '%permission denied%');
select pg_temp.expect_error($q$ select public.apply_claim(gen_random_uuid(), 'user', null) $q$, '%permission denied%');

reset role;
