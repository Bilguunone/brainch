-- Private memories for the in-app chat, pins and topic summaries, off-limits topics and the read
-- log. Fictional data only (public repo).

\set ON_ERROR_STOP 1

create function pg_temp.check(p_ok boolean, p_what text) returns void language plpgsql as $$
begin
  if not coalesce(p_ok, false) then raise exception 'FAILED: %', p_what; end if;
  raise notice 'ok: %', p_what;
end $$;

-- who: 'user', 'chat' (the app's chat agent) or 'oauth' (a connector)
create function pg_temp.as_(p_sub text, p_who text default 'user') returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', (jsonb_build_object('sub', p_sub, 'role', 'authenticated')
    || case when p_who = 'oauth' then jsonb_build_object('client_id', 'c0ffee00-0000-4000-8000-000000000001') else '{}' end)::text, false);
  perform set_config('request.headers', case when p_who = 'chat' then '{"x-brainch-agent":"chat"}' else '{}' end, false);
end $$;

create function pg_temp.fails(p_sql text, p_like text) returns boolean language plpgsql as $$
begin
  execute p_sql;
  return false;
exception when others then
  if sqlerrm not like p_like then raise notice 'unexpected error: %', sqlerrm; return false; end if;
  return true;
end $$;

insert into auth.users values ('7a7a7a7a-0000-4000-8000-00000000000a'), ('7b7b7b7b-0000-4000-8000-00000000000b');

set role authenticated;
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a');
select public.propose('{"body":"Robin is my partner.","confidence":"confirmed","sensitivity":"private"}',
  '[{"entity":{"name":"Robin","kind":"person"},"predicate":"note","value":"partner","text":"Robin is my partner.","quote":"Robin is my partner."}]', 'app');
select public.propose('{"body":"I like the bakery on Elm.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":{"name":"Elm Bakery","kind":"place"},"predicate":"note","value":"liked","text":"I like the bakery on Elm.","quote":"I like the bakery on Elm."}]', 'app');
reset role;

create temp table ids as select
  (select id from claims where text = 'Robin is my partner.') as robin_claim,
  (select id from entities where name = 'Robin') as robin,
  (select id from claims where text = 'I like the bakery on Elm.') as elm_claim,
  (select id from entities where name = 'Elm Bakery') as elm;
grant select on ids to authenticated;

-- ===== 1. who sees Private ===================================================
set role authenticated;
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a', 'chat');
select pg_temp.check((select count(*) = 1 from claims where id = (select robin_claim from ids)), 'the chat reads a Private memory');
select pg_temp.check((select count(*) = 1 from entities where id = (select robin from ids)), 'the chat sees a Private topic');
select pg_temp.check((select (public.get_entity('Robin'))->>'found' = 'true'), 'the chat can open a Private topic');
select pg_temp.check(pg_temp.fails('select public.get_settings()', '%agents cannot read settings%'), 'the chat still can''t read settings');

select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a', 'oauth');
select pg_temp.check((select count(*) = 0 from claims where id = (select robin_claim from ids)), 'a connector can''t read a Private memory');
select pg_temp.check((select count(*) = 1 from claims where id = (select elm_claim from ids)), 'a connector reads a Shared memory');
-- a connector that also sends the chat header is still a connector
select set_config('request.headers', '{"x-brainch-agent":"chat"}', false);
select pg_temp.check((select count(*) = 0 from claims where id = (select robin_claim from ids)), 'the chat header doesn''t lift a connector''s ceiling');

-- the chat can supersede a Private memory, a connector can't even find it
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a', 'oauth');
select pg_temp.check(pg_temp.fails(format(
  $q$select public.propose('{"body":"Robin is now my spouse.","confidence":"confirmed","sensitivity":"private"}',
     '[{"op":"supersede","target_id":"%s","predicate":"note","value":"spouse","text":"Robin is now my spouse.","quote":"Robin is now my spouse."}]', 'mcp')$q$,
  (select robin_claim from ids)), '%not found or not active%'), 'a connector can''t supersede a Private memory');
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a', 'chat');
select pg_temp.check((select (public.propose('{"body":"Robin is now my spouse.","confidence":"confirmed","sensitivity":"private"}',
  jsonb_build_array(jsonb_build_object('op', 'supersede', 'target_id', robin_claim, 'predicate', 'note', 'value', 'spouse',
    'text', 'Robin is now my spouse.', 'quote', 'Robin is now my spouse.')), 'chat'))->'claims'->0->>'status' = 'pending' from ids),
  'the chat proposes a change to a Private memory, and it waits in the Inbox');

-- ===== 2. pins and your own summary ==========================================
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a');
select pg_temp.check((select (public.set_pinned(elm, true))->>'pinned' = 'true' from ids), 'pin a topic');
select pg_temp.check((select pinned_at is not null from entities where id = (select elm from ids)), 'the pin is saved');
select pg_temp.check((select (public.set_pinned(elm, false))->>'pinned' = 'false' from ids), 'unpin it');
select pg_temp.check((select (public.set_topic_brief(elm, '  Our Saturday spot.  '))->>'pinned_brief' = 'Our Saturday spot.' from ids), 'write a topic summary');
select pg_temp.check((select (public.set_topic_brief(elm, ''))->>'pinned_brief' is null from ids), 'an empty summary clears it');
select pg_temp.as_('7b7b7b7b-0000-4000-8000-00000000000b');
select pg_temp.check(pg_temp.fails(format('select public.set_pinned(%L, true)', (select elm from ids)), '%topic not found%'), 'another user can''t pin A''s topic');
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a', 'chat');
select pg_temp.check(pg_temp.fails(format('select public.set_topic_brief(%L, ''x'')', (select elm from ids)), '%agents cannot%'), 'the chat can''t write summaries');

-- ===== 3. off-limits =========================================================
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a');
select pg_temp.check((select (public.set_off_limits(array[' Health ', 'health', 'Elm Bakery', '']))->'off_limits' = '["Health", "Elm Bakery"]'::jsonb),
  'set off-limits topics, trimmed and deduplicated');
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a', 'oauth');
select pg_temp.check(pg_temp.fails($q$select public.propose('{"body":"My knee needs healthcare.","confidence":"confirmed","sensitivity":"private"}',
  '[{"entity":{"name":"me"},"predicate":"note","value":"knee","text":"My knee needs healthcare.","quote":"My knee needs healthcare."}]', 'mcp')$q$,
  '%off_limits: the user marked "Health"%'), 'a connector can''t save an off-limits topic');
select pg_temp.check(pg_temp.fails($q$select public.propose('{"body":"I sprained my ankle.","confidence":"confirmed","sensitivity":"health"}',
  '[{"entity":{"name":"me"},"predicate":"note","value":"ankle","text":"I sprained my ankle.","quote":"I sprained my ankle.","sensitivity":"health"}]', 'mcp')$q$,
  '%off_limits%'), 'health-class memories count as the Health topic');
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a', 'chat');
select pg_temp.check(pg_temp.fails($q$select public.propose('{"body":"The Elm Bakery croissants are great.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":{"name":"Elm Bakery","kind":"place"},"predicate":"note","value":"croissants","text":"The Elm Bakery croissants are great.","quote":"The Elm Bakery croissants are great."}]', 'chat')$q$,
  '%off_limits%'), 'the chat can''t save about an off-limits topic either');
reset role;
select pg_temp.check((select count(*) = 0 from sources where body in ('My knee needs healthcare.', 'The Elm Bakery croissants are great.')),
  'a blocked save leaves nothing behind');
set role authenticated;
select pg_temp.check((select (public.propose('{"body":"I walked to the park.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":{"name":"me"},"predicate":"note","value":"park","text":"I walked to the park.","quote":"I walked to the park."}]', 'chat'))->'claims'->0->>'status' = 'pending'),
  'other topics still save');
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a');
select pg_temp.check((select (public.propose('{"body":"My knee needs healthcare.","confidence":"confirmed","sensitivity":"private"}',
  '[{"entity":{"name":"me"},"predicate":"note","value":"knee","text":"My knee needs healthcare.","quote":"My knee needs healthcare."}]', 'app'))->'claims'->0->>'status' = 'active'),
  'the user can still save it themselves');

-- ===== 4. read log ===========================================================
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a', 'oauth');
select public.log_read('search', (select array[elm_claim, robin_claim] from ids), (select array[elm] from ids));
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a', 'chat');
select public.log_read('get_entity', (select array[robin_claim] from ids), (select array[robin] from ids));
select pg_temp.as_('7b7b7b7b-0000-4000-8000-00000000000b', 'oauth');
select public.log_read('search', (select array[elm_claim] from ids), '{}');
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a');
select public.log_read('search', (select array[elm_claim] from ids), '{}');   -- the user's own reads aren't logged
reset role;
select pg_temp.check((select claim_ids = array[elm_claim] from agent_reads, ids
                       where actor like 'agent:c0ffee00%' and owner_id = '7a7a7a7a-0000-4000-8000-00000000000a'),
  'a connector''s log keeps only memories it could see');
select pg_temp.check((select count(*) = 0 from agent_reads where owner_id = '7b7b7b7b-0000-4000-8000-00000000000b' and cardinality(claim_ids) > 0),
  'another user''s memories never land in someone''s log');
select pg_temp.check((select count(*) = 2 from agent_reads where owner_id = '7a7a7a7a-0000-4000-8000-00000000000a'), 'the user''s own reads aren''t logged');
set role authenticated;
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a');
select pg_temp.check((select jsonb_array_length(public.connector_reads()) = 2), 'one row per reader');
select pg_temp.check((select r->>'client_id' = 'c0ffee00-0000-4000-8000-000000000001' and (r->>'reads_7d')::int = 1
                        from jsonb_array_elements(public.connector_reads()) r where r->>'actor' like 'agent:c0ffee00%'),
  'the connector row carries its client id and count');
select pg_temp.check((select r->>'name' = 'Brainch chat' and r->>'client_id' is null
                        from jsonb_array_elements(public.connector_reads()) r where r->>'actor' = 'agent:brainch-chat'),
  'the chat row is named and has no client id');
select pg_temp.check((select (public.memory_reads(p_claim => robin_claim))->0->>'name' = 'Brainch chat' from ids), 'who read one memory');
select pg_temp.check((select jsonb_array_length(public.memory_reads(p_entity => elm)) = 1 from ids), 'who read one topic');
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a', 'oauth');
select pg_temp.check(pg_temp.fails('select public.connector_reads()', '%agents cannot%'), 'agents can''t read the read log');
select pg_temp.check((select count(*) = 0 from agent_reads), 'nor read its table');
reset role;

-- ===== 5. what a read showed, for the floor of what the chat saves ===========
-- A Shared project whose summary line prints a Private goal. The line comes back with only the
-- project's id, so a reply built on it must still be saved as Private (Codex review on PR 11).
set role authenticated;
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a');
select public.propose('{"body":"Quiet Move is my weekend project.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":{"name":"Quiet Move","kind":"project"},"predicate":"note","value":"weekend","text":"Quiet Move is my weekend project.","quote":"Quiet Move is my weekend project."}]', 'app');
select public.propose('{"body":"For Quiet Move I want to leave the city before the lease ends.","confidence":"confirmed","sensitivity":"private"}',
  '[{"entity":{"name":"Quiet Move","kind":"project"},"predicate":"goal","value":"leave the city before the lease ends","text":"Leave the city before the lease ends.","quote":"I want to leave the city before the lease ends."}]', 'app');
reset role;
create temp table qm as select (select id from entities where name = 'Quiet Move') as e;
grant select on qm to authenticated;
set role authenticated;

select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a');
select pg_temp.check((select sensitivity = 'normal' from entities where id = (select e from qm)), 'the project itself is Shared');
select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a', 'chat');
select pg_temp.check((select (public.get_entity(e::text, 'line'))->>'line' like '%Leave the city%' from qm),
  'the chat''s summary line prints the Private goal, with no claim id');
select pg_temp.check((select 'private' = any (public.shown_sensitivities('{}', array[e])) from qm),
  'a read that showed only the line still counts as Private');
select pg_temp.check((select public.shown_sensitivities('{}', array[elm]) = '{normal}' from ids),
  'a Shared topic with nothing Private in its line stays Shared');
select pg_temp.check((select 'private' = any (public.shown_sensitivities('{}', array[robin])) from ids),
  'a Private topic counts as Private');
select pg_temp.check((select public.shown_sensitivities(array[robin_claim], '{}') = '{private}' from ids),
  'a Private memory read by id counts as Private');
select pg_temp.check((select public.shown_sensitivities(null, null) = '{}'), 'nothing shown, nothing counted');

select pg_temp.as_('7a7a7a7a-0000-4000-8000-00000000000a', 'oauth');
select pg_temp.check((select coalesce((public.get_entity(e::text, 'line'))->>'line', '') not like '%Leave the city%' from qm),
  'a connector''s summary line leaves the Private goal out');
select pg_temp.check((select public.shown_sensitivities('{}', array[e]) = '{normal}' from qm),
  'and a connector learns nothing about it from the floor');
select pg_temp.as_('7b7b7b7b-0000-4000-8000-00000000000b');
select pg_temp.check((select public.shown_sensitivities(array[robin_claim], array[robin, elm]) = '{}' from ids),
  'another user''s rows count for nothing');
reset role;

delete from auth.users where id in ('7a7a7a7a-0000-4000-8000-00000000000a', '7b7b7b7b-0000-4000-8000-00000000000b');
