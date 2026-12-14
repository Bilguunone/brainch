-- Chat references, actions, request ids and the history read: references are re-checked on every
-- read (ownership, retirement, merges), actions are
-- allowlisted, the raw transcript is closed to clients, and request ids are unique per user.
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

create function pg_temp.affected(p_sql text) returns int language plpgsql as $$
declare n int;
begin
  execute p_sql;
  get diagnostics n = row_count;
  return n;
end $$;

create function pg_temp.as_(p_sub text, p_mode text default 'user') returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    jsonb_build_object('sub', p_sub, 'role', 'authenticated',
                       'client_id', case when p_mode in ('user', 'chat') then null else p_mode end)::text, false);
  perform set_config('request.headers',
    case when p_mode = 'chat' then '{"x-brainch-agent":"chat"}' else '{}' end, false);
end $$;

insert into auth.users values ('5a5a5a5a-0000-4000-8000-00000000000a'), ('5b5b5b5b-0000-4000-8000-00000000000b');

-- ===== A's memories ==========================================================
set role authenticated;
select pg_temp.as_('5a5a5a5a-0000-4000-8000-00000000000a');
select public.propose('{"body":"Wren keeps bees.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":{"name":"Wren","kind":"person"},"predicate":"trait","value":"keeps bees","text":"Wren keeps bees.","quote":"Wren keeps bees."}]', 'app');
select public.propose('{"body":"Wren sells honey.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":"Wren","predicate":"trait","value":"sells honey","text":"Wren sells honey.","quote":"Wren sells honey."}]', 'app');
select public.propose('{"body":"Wren is saving for a sabbatical.","confidence":"confirmed","sensitivity":"financial"}',
  '[{"entity":"Wren","predicate":"note","value":"saving for a sabbatical","text":"Wren is saving for a sabbatical.","quote":"Wren is saving for a sabbatical."}]', 'app');
select public.propose('{"body":"My blood pressure runs high.","confidence":"confirmed","sensitivity":"health"}',
  '[{"entity":"me","predicate":"note","value":"blood pressure runs high","text":"My blood pressure runs high.","quote":"My blood pressure runs high."}]', 'app');
reset role;

-- fixed ids for the rows below
create temp table ids as select
  (select id from entities where name = 'Wren')                                  as wren,
  (select id from claims where text = 'Wren keeps bees.')                        as bees,
  (select id from claims where text = 'Wren sells honey.')                       as honey,
  (select id from claims where text = 'Wren is saving for a sabbatical.')        as sabbatical,
  (select id from claims where text = 'My blood pressure runs high.')            as bp,
  'c1c1c1c1-0000-4000-8000-000000000001'::uuid as conv,
  'c1c1c1c1-0000-4000-8000-000000000002'::uuid as conv2,
  'c1c1c1c1-0000-4000-8000-000000000011'::uuid as u1,
  'c1c1c1c1-0000-4000-8000-000000000012'::uuid as a1_old,
  'c1c1c1c1-0000-4000-8000-000000000013'::uuid as a1,
  'c1c1c1c1-0000-4000-8000-000000000021'::uuid as u2,
  'c1c1c1c1-0000-4000-8000-000000000022'::uuid as a2,
  'c1c1c1c1-0000-4000-8000-000000000031'::uuid as req1;
grant select on ids to authenticated;

-- What the chat function stores (service role). A's reply cites a Shared memory, the private memory
-- the user attached, a private memory nobody attached, and an id that doesn't exist.
insert into chat_conversations (id, owner_id, title) select conv, '5a5a5a5a-0000-4000-8000-00000000000a', 'Bees' from ids;
insert into chat_conversations (id, owner_id, title) select conv2, '5a5a5a5a-0000-4000-8000-00000000000a', 'Other' from ids;
insert into chat_messages (id, conversation_id, owner_id, role, text, api_json, request_id, retrieved)
  select u1, conv, '5a5a5a5a-0000-4000-8000-00000000000a', 'user', 'Tell me about Wren', '[]', req1,
         jsonb_build_object('entities', '[]'::jsonb, 'claims', jsonb_build_array(sabbatical)) from ids;
insert into chat_attachments (id, owner_id, conversation_id, message_id, type, ref_id, title, summary, body, sensitivity)
  select gen_random_uuid(), '5a5a5a5a-0000-4000-8000-00000000000a', conv, u1, 'memory', sabbatical, 'Sabbatical',
         'Wren is saving for a sabbatical.', 'Wren is saving for a sabbatical.', 'financial' from ids;
insert into chat_messages (id, conversation_id, owner_id, role, text, api_json, reply_to, status)
  select a1_old, conv, '5a5a5a5a-0000-4000-8000-00000000000a', 'assistant', 'First try', '[]', u1, 'complete' from ids;
insert into chat_messages (id, conversation_id, owner_id, role, text, api_json, reply_to, status, "references", actions, retrieved)
  select a1, conv, '5a5a5a5a-0000-4000-8000-00000000000a', 'assistant', 'Wren keeps bees and sells honey.', '[{"secret":"transcript"}]', u1, 'complete',
    jsonb_build_object(
      'entities', jsonb_build_array(jsonb_build_object('id', wren), jsonb_build_object('id', 'c1c1c1c1-0000-4000-8000-0000000000ff')),
      'claims', jsonb_build_array(
        jsonb_build_object('id', honey, 'entity_id', wren),
        jsonb_build_object('id', bees, 'entity_id', wren),
        jsonb_build_object('id', sabbatical, 'entity_id', wren),
        jsonb_build_object('id', bp, 'entity_id', wren),
        jsonb_build_object('id', 'c1c1c1c1-0000-4000-8000-0000000000fe', 'entity_id', wren))),
    jsonb_build_array(
      jsonb_build_object('type', 'open_topic', 'entity_id', wren, 'label', 'Explore Wren'),
      jsonb_build_object('type', 'open_topic', 'entity_id', 'c1c1c1c1-0000-4000-8000-0000000000ff', 'label', 'Explore nothing'),
      jsonb_build_object('type', 'open_url', 'url', 'https://example.com', 'label', 'Open'),
      jsonb_build_object('type', 'review_inbox', 'label', 'Review memories')),
    jsonb_build_object('entities', jsonb_build_array(wren), 'claims', jsonb_build_array(bees, honey))
  from ids;
update chat_messages set replaced_by = (select a1 from ids) where id = (select a1_old from ids);
-- the same private memory cited in a conversation where it was never attached
insert into chat_messages (id, conversation_id, owner_id, role, text, api_json)
  select u2, conv2, '5a5a5a5a-0000-4000-8000-00000000000a', 'user', 'Money?', '[]' from ids;
insert into chat_messages (id, conversation_id, owner_id, role, text, api_json, reply_to, "references")
  select a2, conv2, '5a5a5a5a-0000-4000-8000-00000000000a', 'assistant', 'No idea.', '[]', u2,
    jsonb_build_object('entities', '[]'::jsonb, 'claims', jsonb_build_array(jsonb_build_object('id', sabbatical, 'entity_id', wren)))
  from ids;

-- ===== 1. history read =======================================================
set role authenticated;
select pg_temp.as_('5a5a5a5a-0000-4000-8000-00000000000a');
create temp table h (r jsonb);
grant all on h to authenticated;
insert into h select public.chat_history((select conv from ids));

select pg_temp.check((select jsonb_array_length(r) = 2 from h), 'history leaves out the replaced reply');
select pg_temp.check((select r->0->>'role' = 'user' and r->1->>'role' = 'assistant' from h), 'oldest first');
select pg_temp.check((select r->0->>'request_id' = (select req1::text from ids) and r->1->>'reply_to' = (select u1::text from ids) from h),
  'request_id and reply_to are in history');
select pg_temp.check((select not (r->1 ? 'api_json') and not (r->1 ? 'retrieved') and not (r->1 ? 'wrote') from h),
  'history carries no transcript, candidates or write log');
select pg_temp.check((select r->1->'references'->'claims' = jsonb_build_array(
    jsonb_build_object('id', honey, 'entity_id', wren), jsonb_build_object('id', bees, 'entity_id', wren),
    jsonb_build_object('id', sabbatical, 'entity_id', wren), jsonb_build_object('id', bp, 'entity_id', (select entity_id from claims where id = bp))) from h, ids),
  'references keep order, Private ones included (the in-app chat reads them); the unknown id drops');
select pg_temp.check((select r->1->'references'->'entities' = jsonb_build_array(jsonb_build_object('id', wren)) from h, ids),
  'unknown entities drop');
select pg_temp.check((select r->1->'actions' = jsonb_build_array(
    jsonb_build_object('type', 'open_topic', 'entity_id', wren, 'label', 'Explore Wren'),
    jsonb_build_object('type', 'review_inbox', 'label', 'Review memories')) from h, ids),
  'actions: only allowlisted types with live targets');
select pg_temp.check((select public.chat_history(conv2)->1->'references'->'claims' = jsonb_build_array(jsonb_build_object('id', sabbatical, 'entity_id', wren)) from ids),
  'a Private memory shows in a conversation it was never attached to');

-- paging backward
select pg_temp.check((select jsonb_array_length(public.chat_history(conv, 1)) = 1
                         and public.chat_history(conv, 1)->0->>'id' = a1::text from ids), 'p_limit takes the newest');
select pg_temp.check((select public.chat_history(conv, 10, (public.chat_history(conv, 1)->0->>'seq')::bigint)->0->>'id' = u1::text from ids),
  'p_before_seq pages backward');

-- ===== 2. removed references ==================================================
reset role;
update claims set status = 'retracted' where id = (select honey from ids);
set role authenticated;
select pg_temp.as_('5a5a5a5a-0000-4000-8000-00000000000a');
select pg_temp.check((select not (public.chat_history(conv)->1->'references'->'claims' @> jsonb_build_array(jsonb_build_object('id', honey, 'entity_id', wren))) from ids),
  'a retired memory drops out of old answers');
reset role;
update entities set sensitivity = 'private' where id = (select wren from ids);
set role authenticated;
select pg_temp.as_('5a5a5a5a-0000-4000-8000-00000000000a');
select pg_temp.check((select public.chat_history(conv)->1->'references'->'entities' = jsonb_build_array(jsonb_build_object('id', wren))
                         and jsonb_array_length(public.chat_history(conv)->1->'actions') = 2 from ids),
  'a topic made Private keeps its reference and open_topic action');
reset role;
update entities set sensitivity = 'normal' where id = (select wren from ids);
insert into entities (id, owner_id, kind, name, created_by) values ('c1c1c1c1-0000-4000-8000-0000000000aa', '5a5a5a5a-0000-4000-8000-00000000000a', 'person', 'Wren B.', 'user');
update entities set merged_into = 'c1c1c1c1-0000-4000-8000-0000000000aa' where id = (select wren from ids);
set role authenticated;
select pg_temp.as_('5a5a5a5a-0000-4000-8000-00000000000a');
select pg_temp.check((select public.chat_history(conv)->1->'references'->'entities' = '[]'::jsonb from ids),
  'a merged-away topic drops');
reset role;
update entities set merged_into = null where id = (select wren from ids);
delete from entities where id = 'c1c1c1c1-0000-4000-8000-0000000000aa';
delete from chat_attachments where conversation_id = (select conv from ids);
set role authenticated;
select pg_temp.as_('5a5a5a5a-0000-4000-8000-00000000000a');
select pg_temp.check((select public.chat_history(conv)->1->'references'->'claims' @> jsonb_build_array(jsonb_build_object('id', sabbatical, 'entity_id', wren)) from ids),
  'removing the attachment leaves the reference to the owner''s own memory');

-- ===== 3. other accounts and agents ===========================================
select pg_temp.as_('5b5b5b5b-0000-4000-8000-00000000000b');
select pg_temp.check((select public.chat_history(conv) = '[]'::jsonb from ids), 'another user gets an empty history');
select pg_temp.check((select public.chat_live_references(conv, jsonb_build_object('entities', jsonb_build_array(jsonb_build_object('id', wren)),
    'claims', jsonb_build_array(jsonb_build_object('id', bees, 'entity_id', wren)))) = '{"entities":[],"claims":[]}'::jsonb from ids),
  'another user resolves none of A''s ids');
select pg_temp.check((select public.chat_live_actions(jsonb_build_array(jsonb_build_object('type','open_topic','entity_id',wren,'label','x'))) = '[]'::jsonb from ids),
  'another user gets no action on A''s topic');
select pg_temp.check((select count(*) = 0 from chat_messages where request_id = (select req1 from ids)), 'another user can''t look up A''s request id');
select pg_temp.as_('5a5a5a5a-0000-4000-8000-00000000000a', 'chat');
select pg_temp.check((select public.chat_history(conv) = '[]'::jsonb from ids), 'the chat agent session can''t read history');
select pg_temp.as_('5a5a5a5a-0000-4000-8000-00000000000a', 'dddddddd-dddd-dddd-dddd-dddddddddddd');
select pg_temp.check((select public.chat_history(conv) = '[]'::jsonb from ids), 'an OAuth agent can''t read history');

-- ===== 4. the raw transcript is closed; the old history query still works =====
select pg_temp.as_('5a5a5a5a-0000-4000-8000-00000000000a');
select pg_temp.expect_error($$select api_json from chat_messages$$, '%permission denied%');
select pg_temp.expect_error($$select retrieved from chat_messages$$, '%permission denied%');
select pg_temp.expect_error($$select wrote from chat_messages$$, '%permission denied%');
select pg_temp.check((select count(*) = 3 from (select id, role, text, attachments, tools, memories, status, created_at
                        from chat_messages where conversation_id = (select conv from ids) order by seq) q),
  'the documented history query (old clients) still works');
select pg_temp.check((select count(*) = 1 from chat_messages where conversation_id = (select conv from ids)
                        and "references" is not null and actions is not null and request_id is not null),
  'the new columns are readable');
select pg_temp.expect_error($$insert into chat_messages (conversation_id, role, text, api_json) select conv, 'assistant', 'forged', '[]' from ids$$, '%permission denied%');
select pg_temp.expect_error($$update chat_messages set text = 'edited'$$, '%permission denied%');
select pg_temp.expect_error($$insert into chat_attachments (conversation_id, type, title, summary, body, sensitivity) select conv, 'link', 'x', 'x', 'x', 'normal' from ids$$, '%permission denied%');
select pg_temp.check(pg_temp.affected($$update chat_conversations set title = 'Renamed' where id = 'c1c1c1c1-0000-4000-8000-000000000002'$$) = 1,
  'rename still works');

-- ===== 5. request ids are unique per user ====================================
reset role;
select pg_temp.expect_error($$insert into chat_messages (conversation_id, owner_id, role, text, api_json, request_id)
  select conv, '5a5a5a5a-0000-4000-8000-00000000000a', 'user', 'again', '[]', req1 from ids$$, '%duplicate key%');
insert into chat_conversations (id, owner_id, title) values ('c1c1c1c1-0000-4000-8000-000000000003', '5b5b5b5b-0000-4000-8000-00000000000b', 'B');
insert into chat_messages (conversation_id, owner_id, role, text, api_json, request_id)
  select 'c1c1c1c1-0000-4000-8000-000000000003', '5b5b5b5b-0000-4000-8000-00000000000b', 'user', 'mine', '[]', req1 from ids;
select pg_temp.check(true, 'two users can''t collide on a request id');

-- ===== 6. deleting still works and cascades ==================================
set role authenticated;
select pg_temp.as_('5a5a5a5a-0000-4000-8000-00000000000a');
select pg_temp.check(pg_temp.affected($$delete from chat_conversations where id = 'c1c1c1c1-0000-4000-8000-000000000001'$$) = 1, 'A deletes a conversation');
reset role;
select pg_temp.check((select count(*) = 0 from chat_messages where conversation_id = (select conv from ids)), 'its messages are gone');

delete from auth.users where id in ('5a5a5a5a-0000-4000-8000-00000000000a', '5b5b5b5b-0000-4000-8000-00000000000b');
