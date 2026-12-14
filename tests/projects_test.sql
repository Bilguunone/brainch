-- Projects (items, locators, work log, handoffs), save-time "affects" and what_changed.
-- Fictional data only (public repo).

\set ON_ERROR_STOP 1

create function pg_temp.check(p_ok boolean, p_what text) returns void language plpgsql as $$
begin
  if not coalesce(p_ok, false) then raise exception 'FAILED: %', p_what; end if;
  raise notice 'ok: %', p_what;
end $$;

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

-- a 384-dim unit vector pointing along axis n
create function pg_temp.axis(n int) returns text language sql as $$
  select '[' || string_agg(case when i = n then '1' else '0' end, ',' order by i) || ']' from generate_series(1, 384) i
$$;

insert into auth.users values ('8a8a8a8a-0000-4000-8000-00000000000a'), ('8b8b8b8b-0000-4000-8000-00000000000b');
create temp table t (k text primary key, v jsonb);
grant all on t to authenticated;

set role authenticated;

-- ----- work log from a connector: creates the project and learns where it lives
select pg_temp.as_('8a8a8a8a-0000-4000-8000-00000000000a', 'oauth');
insert into t values ('log1', public.log_work('Tern', '[
    {"kind":"change","text":"Moved the Send button down 2px","why":"it clipped on the small phone","files":["Chat/Composer.swift"]},
    {"kind":"note","text":"Tried a blurred header, reverted, too busy"},
    {"kind":"bogus","text":"x"}]',
  'git@github.com:Ann/tern-app.git', '/Users/ann/Code/tern-app', '{"branch":"chat-polish","commit":"a1b2c3d","secret":"nope"}', 's1', 'claude-code'));
select pg_temp.check((select (v->>'logged')::int = 2 and jsonb_array_length(v->'skipped') = 1 from t where k = 'log1'), 'log_work logs good entries, skips a bad kind');
select pg_temp.check((select git = '{"branch":"chat-polish","commit":"a1b2c3d"}'::jsonb from work_log limit 1), 'git pointer keeps only known fields');

-- found again by repo (any spelling) and by a folder inside the project, with no name
select pg_temp.check((select matched_by = 'repo' from public.find_project(null, 'https://github.com/ann/tern-app', null)), 'project found by repo url');
select pg_temp.check((select matched_by = 'folder' from public.find_project(null, null, '/Users/ann/Code/tern-app/Sources/Chat')), 'project found by a folder inside it');
select pg_temp.check((select matched_by = 'name' from public.find_project('tern', null, null)), 'project found by loose name');
select pg_temp.check(pg_temp.fails($$select public.log_work(null, '[{"text":"x"}]', null, '/elsewhere')$$, '%no project matches%'), 'unknown place without a name is refused');

-- off-limits topics are skipped in the log
reset role;
insert into user_settings (owner_id, off_limits) values ('8a8a8a8a-0000-4000-8000-00000000000a', '{salary}')
  on conflict (owner_id) do update set off_limits = excluded.off_limits;
set role authenticated;
select pg_temp.check((select (r->>'logged')::int = 0 from public.log_work('Tern', '[{"text":"Asked about my salary band"}]') r), 'off-limits entry not logged');
select pg_temp.check((select (r->>'saved')::boolean = false from public.save_handoff('Tern', '{"state":"salary talk"}') r), 'off-limits handoff not saved');

-- ----- handoffs: latest wins, the user can undo
select public.save_handoff('Tern', '{"goal":"Polish chat","state":"Composer done","next":"Fix header on small phones","open":["Blur or solid header?"]}',
                           null, null, '{"repo":"github.com/ann/tern-app","branch":"chat-polish","commit":"a1b2c3d"}');
select public.log_work('Tern', '[{"kind":"decision","text":"Header is solid, not blurred"}]');
insert into t values ('resume', public.resume_project(null, 'github.com/ann/tern-app'));
select pg_temp.check((select v->'handoff'->>'next' = 'Fix header on small phones' from t where k = 'resume'), 'resume returns the handoff');
select pg_temp.check((select jsonb_array_length(v->'log_since_handoff') = 1 and jsonb_array_length(v->'log_before_handoff') = 2 from t where k = 'resume'),
  'resume splits the log at the handoff');
select pg_temp.check((select v->'git'->>'commit' = 'a1b2c3d' from t where k = 'resume'), 'resume returns the git pointer');
select public.save_handoff('Tern', '{"state":"Header done","next":"Ship it"}');
select pg_temp.check(pg_temp.fails($$select public.undo_handoff((select id from entities where name = 'Tern'))$$, '%agents cannot undo%'), 'agents cannot undo a handoff');
select pg_temp.as_('8a8a8a8a-0000-4000-8000-00000000000a');
select public.undo_handoff((select id from entities where name = 'Tern'));
select pg_temp.check((select public.resume_project('Tern')->'handoff'->>'next' = 'Fix header on small phones'), 'undo brings back the earlier handoff');
select pg_temp.check((select count(*) = 0 from public.search_claims('Send button header', null)), 'work log never shows up in memory search');

-- ----- privacy: a Private project is invisible to connectors, its log too
select public.propose('{"body":"Secret garden is my private side project.","confidence":"confirmed","sensitivity":"private"}',
  '[{"entity":{"name":"Secret Garden","kind":"project"},"predicate":"note","value":"private","text":"Secret garden is a private side project.","quote":"Secret garden is my private side project."}]', 'app');
select public.log_work('Secret Garden', '[{"text":"Planted the first bed"}]');
select pg_temp.as_('8a8a8a8a-0000-4000-8000-00000000000a', 'oauth');
select pg_temp.check((select (public.resume_project('Secret Garden')->>'found')::boolean = false), 'connector cannot resume a Private project');
select pg_temp.check((select count(*) = 0 from work_log where text like 'Planted%'), 'connector cannot read a Private project''s log');
select pg_temp.check(pg_temp.fails($$select public.log_work('Secret Garden', '[{"text":"x"}]')$$, '%project not found%'), 'connector cannot write to a Private project');
select pg_temp.as_('8a8a8a8a-0000-4000-8000-00000000000a', 'chat');
select pg_temp.check((select (public.resume_project('Secret Garden')->>'found')::boolean), 'in-app chat can resume a Private project');

-- another user sees nothing
select pg_temp.as_('8b8b8b8b-0000-4000-8000-00000000000b');
select pg_temp.check((select count(*) = 0 from work_log) and (select count(*) = 0 from handoffs), 'another user sees no log or handoffs');
select pg_temp.check((select (public.resume_project(null, 'github.com/ann/tern-app')->>'found')::boolean = false), 'another user cannot resume by repo');

-- ----- project items: hypothesis -> decided keeps one lineage and logs the reason
select pg_temp.as_('8a8a8a8a-0000-4000-8000-00000000000a');
select public.propose('{"body":"Bet: people want a solid header. Test: ask five people."}',
  '[{"entity":"Tern","predicate":"hypothesis","value":"solid header","text":"Bet: people want a solid header.","quote":"people want a solid header","reason":"from the polish chat"}]', 'app');
select public.propose('{"body":"We tested it: everyone picked the solid header, so it is decided."}',
  ('[{"op":"supersede","target_id":"' || (select id from claims where predicate = 'hypothesis') || '","entity":"Tern","predicate":"decided","value":"solid header","text":"The header is solid.","quote":"everyone picked the solid header","reason":"five of five picked it"}]')::jsonb, 'app');
select public.propose('{"body":"Not now: a chat bubble theme picker, nobody asked for it."}',
  '[{"entity":"Tern","predicate":"not_now","value":"theme picker","text":"Not now: a chat bubble theme picker.","quote":"a chat bubble theme picker","reason":"nobody asked for it"}]', 'app');
insert into t values ('board', public.project_board((select id from entities where name = 'Tern')));
select pg_temp.check((select jsonb_array_length(v->'decided') = 1 and jsonb_array_length(v->'hypotheses') = 0 from t where k = 'board'), 'board shows the moved item once, as decided');
select pg_temp.check((select exists (select 1 from jsonb_array_elements(v->'decision_log') x
                        where x->>'change' = 'moved' and x->>'from' = 'hypothesis' and x->>'reason' = 'five of five picked it') from t where k = 'board'),
  'decision log shows the move and its reason');
select pg_temp.check((select (v->'not_now'->0->>'reason') = 'nobody asked for it' from t where k = 'board'), 'not now keeps its reason');
select pg_temp.check((select jsonb_agg(x->>'predicate' order by x->>'created_at') = '["hypothesis","decided"]'
                        from jsonb_array_elements(public.claim_history((select id from claims where predicate = 'decided'))->'versions') x),
  'item history shows the status of each version');
select pg_temp.check(pg_temp.fails($$select public.propose('{"body":"Tern lives in a box."}', ('[{"op":"supersede","target_id":"' || (select id from claims where predicate = 'decided') || '","entity":"Tern","predicate":"note","value":"box","text":"Tern lives in a box.","quote":"Tern lives in a box."}]')::jsonb, 'app')$$, '%same entity and predicate%'),
  'a supersede still cannot jump outside the project statuses');
select pg_temp.check((select count(*) = 1 from public.not_now_matches((select id from entities where name = 'Tern'), 'Add a theme picker for chat bubble colors')), 'not-now guard finds the earlier kill by words');
select pg_temp.check((select count(*) = 0 from public.not_now_matches((select id from entities where name = 'Tern'), 'Ship the onboarding')), 'not-now guard stays quiet otherwise');

-- the Inbox warns when an agent re-proposes something that was cut
select pg_temp.as_('8a8a8a8a-0000-4000-8000-00000000000a', 'oauth');
select public.propose('{"body":"Let us add a chat bubble theme picker.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":"Tern","predicate":"next_step","value":"theme picker","text":"Add a chat bubble theme picker.","quote":"add a chat bubble theme picker","reason":"user asked in chat"}]', 'mcp');
select pg_temp.as_('8a8a8a8a-0000-4000-8000-00000000000a');
select pg_temp.check((select bool_or(jsonb_array_length(cl->'not_now') = 1 and cl->>'reason' = 'user asked in chat' and (cl->>'project_item')::boolean)
                        from jsonb_array_elements(public.inbox_cards()) card, jsonb_array_elements(card->'claims') cl),
  'inbox card shows the earlier Not now and the reason');

-- ----- affects and what_changed: the keyboard behind the back pain
select public.propose('{"body":"I bought a tall mechanical keyboard in April."}',
  '[{"entity":"me","predicate":"owns","value":{"name":"tall mechanical keyboard","kind":"thing"},"text":"Bought a tall mechanical keyboard.","quote":"bought a tall mechanical keyboard","valid_from":"2026-04-10"}]', 'app');
select public.propose('{"body":"I run three times a week."}',
  '[{"entity":"me","predicate":"pattern","value":"runs","text":"I run three times a week.","quote":"I run three times a week.","valid_from":"2026-05-01"}]', 'app');
reset role;
update claims set affects = '{desk posture,wrists,shoulders,back}', affects_embedding = pg_temp.axis(1)::extensions.vector, enriched_at = now()
 where text like 'Bought a tall%';
update claims set embedding = pg_temp.axis(2)::extensions.vector where text like 'I run%';
set role authenticated;
select pg_temp.as_('8a8a8a8a-0000-4000-8000-00000000000a', 'oauth');
select pg_temp.check((select bool_or(text like 'Bought a tall%') from public.search_claims('why does my back hurt', null)), 'keyword search reaches the keyboard through what it affects');
select pg_temp.check((select bool_or(text like 'Bought a tall%') from public.search_claims('ache', pg_temp.axis(1))), 'semantic search reaches the keyboard through what it affects');
insert into t values ('changed', public.what_changed('2026-12-01', 365, pg_temp.axis(1)));
select pg_temp.check((select v->'changes'->0->>'text' like 'Bought a tall%' and v->'changes'->0->>'change' = 'started' from t where k = 'changed'),
  'what_changed ranks the keyboard first for the back');
select pg_temp.check((select v->'changes'->0->>'on' = '2026-04-10' from t where k = 'changed'), 'what_changed dates it from when it started');
select pg_temp.check((select jsonb_array_length(public.what_changed('2026-03-01', 30)->'changes') = 0), 'what_changed keeps to its window');

reset role;
