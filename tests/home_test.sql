-- App home + You screen tests: home_stats, claim_checks, inbox_cards, confirm, retire, toss.
-- Fictional data only (this repo is public). Runs after engine_test.sql with its own user.

\set ON_ERROR_STOP 1
insert into auth.users values ('33333333-3333-3333-3333-333333333333');
insert into auth.oauth_clients values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Claude');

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

-- ===== 1. stale facts show up in checks, with a plain reason ================
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');

select public.propose(
  format('{"body":"Kestrel started on %s. I prefer oolong tea.","confidence":"confirmed","sensitivity":"normal"}', current_date - 200)::jsonb,
  jsonb_build_array(
    jsonb_build_object('entity', jsonb_build_object('name','Kestrel','kind','project'), 'predicate','status','value','active',
                       'text','Kestrel is active.','quote','Kestrel started','valid_from', (current_date - 200)::text),
    jsonb_build_object('entity','me','predicate','prefers','value','oolong tea',
                       'text','I prefer oolong tea.','quote','I prefer oolong tea.')),
  'app');

select public.propose(
  format('{"body":"I moved to Harbor City on %s.","confidence":"confirmed","sensitivity":"private"}', current_date - 800)::jsonb,
  jsonb_build_array(jsonb_build_object('entity','me','predicate','lives_in',
    'value', jsonb_build_object('name','Harbor City','kind','place'),
    'text','I live in Harbor City.','quote','I moved to Harbor City','valid_from', (current_date - 800)::text)),
  'app');

select pg_temp.check((select count(*) = 2 from public.claim_checks() where kind = 'stale'),
  'status (60 days) and lives_in (1 year) are stale; the fresh preference is not');
select pg_temp.check((select reason like 'Last confirmed %' from public.claim_checks() where predicate = 'status'),
  'stale reason says when it was last confirmed');
select pg_temp.check((select subject = 'Kestrel' and due_on = current_date - 140 from public.claim_checks() where predicate = 'status'),
  'stale item names its subject and when it went stale');
select pg_temp.check((select count(*) = 2 from public.stale_claims), 'stale_claims view agrees');

-- ===== 2. "Still true" restarts the clock, append-only =====================
select pg_temp.check(
  (select bool_and((r->>'ok')::boolean) from jsonb_array_elements(
     public.confirm_claims((select array_agg(claim_id) from public.claim_checks() where predicate = 'status'))) r),
  'confirm_claims succeeds');
select pg_temp.check((select count(*) = 0 from public.claim_checks() where predicate = 'status'), 'confirmed fact is no longer flagged');
select pg_temp.check((select count(*) = 1 from events where op = 'confirm' and actor = 'user'), 'confirm is an event with the user as actor');
select pg_temp.check((select public.last_confirmed(c) = current_date from claims c where predicate = 'status'),
  'last_confirmed moves to today');
select pg_temp.check(
  (select (r->>'ok')::boolean = false from jsonb_array_elements(public.confirm_claims(array[gen_random_uuid()])) r),
  'confirming an unknown id fails just that item');

-- ===== 3. agents: Inbox cards, no confirm, no retire, normal-only checks ===
select pg_temp.as_user('33333333-3333-3333-3333-333333333333', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');

select public.propose(
  '{"kind":"chat","body":"Wren is my climbing partner. I am learning to bake sourdough.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":{"name":"Wren","kind":"person"},"predicate":"trait","value":"climbing partner","text":"Wren is my climbing partner.","quote":"Wren is my climbing partner."},
    {"entity":"me","predicate":"skill","value":"baking sourdough","text":"I am learning to bake sourdough.","quote":"I am learning to bake sourdough."}]',
  'mcp');

select pg_temp.expect_error($q$ select public.confirm_claims((select array_agg(id) from claims where status = 'active')) $q$,
  '%agents cannot confirm%');
select pg_temp.expect_error($q$ select public.retire_claims((select array_agg(id) from claims where status = 'active')) $q$,
  '%agents cannot retire%');
select pg_temp.check((select count(*) = 0 from public.claim_checks() where sensitivity <> 'normal'),
  'agent checks never include private facts');

-- ===== 4. the user's Inbox: one card per source, named writer ==============
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');

select pg_temp.check((select jsonb_array_length(public.inbox_cards()) = 1), 'two pending claims from one chat make one card');
select pg_temp.check((select public.inbox_cards()->0->>'writer' = 'Claude'), 'card names the OAuth app');
select pg_temp.check((select jsonb_array_length(public.inbox_cards()->0->'claims') = 2), 'card carries both claims');

select pg_temp.check((select (public.home_stats()->'inbox'->>'pending')::int = 2
                         and (public.home_stats()->'inbox'->>'cards')::int = 1), 'home_stats counts the inbox');
select pg_temp.check((select (public.home_stats(now() - interval '1 hour')->'since_last_visit'->>'new_from_agents')::int = 2),
  'since-last-visit counts new agent proposals');

-- ===== 5. Keep / Toss =======================================================
select pg_temp.check(
  (select bool_and((r->>'ok')::boolean) from jsonb_array_elements(
     public.review((select array_agg(id) from claims where status = 'pending' and predicate = 'skill'), 'keep')) r),
  'keep the sourdough skill');
select pg_temp.check(
  (select bool_and((r->>'ok')::boolean) from jsonb_array_elements(
     public.review((select array_agg(id) from claims where status = 'pending' and predicate = 'trait'), 'toss')) r),
  'toss is accepted as the app''s word for nope');
select pg_temp.check((select count(*) = 1 from claims where status = 'rejected'), 'tossed claim is rejected, not deleted');
select pg_temp.check((select jsonb_array_length(public.inbox_cards()) = 0), 'inbox is empty after deciding');

-- ===== 6. week + visibility =================================================
select pg_temp.check((select (public.home_stats()->'week'->>'new_memories')::int = 4), 'four memories entered this week');
select pg_temp.check(
  (select (w->>'count')::int = 1 and (w->>'is_agent')::boolean
     from jsonb_array_elements(public.home_stats()->'week'->'writers') w where w->>'name' = 'Claude'),
  'writers credit Claude for the kept claim');
select pg_temp.check(
  (select (w->>'count')::int = 3 from jsonb_array_elements(public.home_stats()->'week'->'writers') w where w->>'name' = 'You'),
  'writers credit the user for their own');
select pg_temp.check(
  (select (v->>'normal')::int = 3 and (v->>'private')::int = 1 and (v->>'visible_to_agents')::int = 3 and (v->>'total')::int = 4
     from (select public.home_stats()->'visibility' v) x),
  'visibility splits what agents can see from private');

-- ===== 7. Retire ============================================================
select pg_temp.check(
  (select bool_and((r->>'ok')::boolean) from jsonb_array_elements(
     public.retire_claims((select array_agg(id) from claims where predicate = 'prefers' and status = 'active'), 'switched to coffee')) r),
  'retire succeeds');
select pg_temp.check((select count(*) = 0 from claims c where predicate = 'prefers' and public.is_current(c)), 'retired fact is not current');
select pg_temp.check((select count(*) = 1 from events where op = 'retract' and actor = 'user' and client = 'app'), 'retire is a user retract event');
select pg_temp.check((select kind = 'typed' and body like 'No longer true: I prefer oolong tea.%switched to coffee' from sources
                       where title = 'Retired in the app'), 'retire leaves its own source with the reason');
select pg_temp.check(
  (select (r->>'ok')::boolean = false from jsonb_array_elements(
     public.retire_claims((select array_agg(id) from claims where predicate = 'prefers' and op = 'assert'))) r),
  'retiring twice fails just that item');

-- ===== 8. single-value conflicts are flagged on both sides =================
reset role;
insert into claims (owner_id, op, status, entity_id, predicate, value_text, text, confidence, sensitivity,
                    source_id, quote, actor, client, decided_at)
select owner_id, 'assert', 'active', entity_id, predicate, null, 'I live in Harbor City (duplicate import).',
       confidence, sensitivity, source_id, quote, actor, 'test-import', now()
  from claims where predicate = 'lives_in';
set role authenticated;
select pg_temp.check((select count(*) = 2 from public.claim_checks() where kind = 'conflict'),
  'both claims in a filled single-value slot are flagged');
select pg_temp.check((select bool_and(reason like 'Conflicts with:%' and cardinality(other_claim_ids) = 1)
                        from public.claim_checks() where kind = 'conflict'), 'conflict reason points at the other claim');
select pg_temp.check((select count(*) = 0 from public.claim_checks() where kind = 'stale' and predicate = 'lives_in'),
  'a conflicting claim is not listed twice');
select pg_temp.check((select (public.home_stats()->'checks'->>'count')::int = 2), 'home_stats counts the checks');

reset role;
