-- In-app chat: the chat agent (the user's session + x-brainch-agent header) is held to the same
-- rules as an OAuth agent, conversations are owner-only and hidden from every agent, and two users
-- can't see or touch each other's chats. Fictional data only (public repo).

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

-- How many rows a statement touched (RLS hides rows instead of raising).
create function pg_temp.affected(p_sql text) returns int language plpgsql as $$
declare n int;
begin
  execute p_sql;
  get diagnostics n = row_count;
  return n;
end $$;

-- p_mode: 'user' (the app), 'chat' (the chat function's agent session), or an OAuth client id.
create function pg_temp.as_(p_sub text, p_mode text default 'user') returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    jsonb_build_object('sub', p_sub, 'role', 'authenticated',
                       'client_id', case when p_mode in ('user', 'chat') then null else p_mode end)::text, false);
  perform set_config('request.headers',
    case when p_mode = 'chat' then '{"x-brainch-agent":"chat","content-type":"application/json"}'
         else '{"content-type":"application/json"}' end, false);
end $$;

insert into auth.users values ('77777777-7777-7777-7777-777777777777'), ('88888888-8888-8888-8888-888888888888');
insert into auth.oauth_clients values ('dddddddd-dddd-dddd-dddd-dddddddddddd', 'Claude') on conflict do nothing;

-- ===== 1. A's memories: one Shared, one Private ===============================
set role authenticated;
select pg_temp.as_('77777777-7777-7777-7777-777777777777');
select public.propose('{"body":"Wren keeps bees.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":{"name":"Wren","kind":"person"},"predicate":"trait","value":"keeps bees","text":"Wren keeps bees.","quote":"Wren keeps bees."}]', 'app');
select public.propose('{"body":"My blood pressure runs high.","confidence":"confirmed","sensitivity":"health"}',
  '[{"entity":"me","predicate":"note","value":"blood pressure runs high","text":"My blood pressure runs high.","quote":"My blood pressure runs high."}]', 'app');

select pg_temp.check(not public.caller_is_agent() and public.current_actor() = 'user',
  'the app session without the header is the user');
select pg_temp.check((select count(*) = 2 from claims where status = 'active'), 'the user sees both memories');

-- ===== 2. the chat agent session is an agent =================================
select pg_temp.as_('77777777-7777-7777-7777-777777777777', 'chat');
select pg_temp.check(public.caller_is_agent(), 'the x-brainch-agent header makes the caller an agent');
select pg_temp.check(public.current_actor() = 'agent:brainch-chat', 'its actor is agent:brainch-chat');
select pg_temp.check((select count(*) = 1 from claims where status = 'active'), 'the chat agent sees only Shared memories');
select pg_temp.check((select bool_and(sensitivity = 'normal') from claims), 'no Private claim reaches the chat agent');
select pg_temp.check((select bool_and(sensitivity = 'normal') from sources), 'no Private source reaches the chat agent');
select pg_temp.check((select count(*) = 0 from public.search_claims('blood pressure', null, null, 10)),
  'search through the chat agent skips Private memories');

create temp table chat_out (r jsonb);
grant all on chat_out to authenticated;
insert into chat_out select public.propose(
  '{"kind":"chat","body":"Wren also sells honey.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":"Wren","predicate":"trait","value":"sells honey","text":"Wren sells honey.","quote":"Wren also sells honey."}]',
  'brainch-chat');
select pg_temp.check((select r->>'routed' = 'inbox' and r->'claims'->0->>'status' = 'pending' from chat_out),
  'chat proposals wait in the Inbox while Auto-add is off');

select pg_temp.expect_error($$select public.review(array(select (r->'claims'->0->>'id')::uuid from chat_out), 'keep')$$,
  '%agents cannot review%');
select pg_temp.expect_error($$select public.set_auto_add(true)$$, '%agents cannot change settings%');
select pg_temp.expect_error($$select public.delete_account('delete everything')$$, '%agents cannot delete%');

select pg_temp.as_('77777777-7777-7777-7777-777777777777');
select pg_temp.check((select actor = 'agent:brainch-chat' and client = 'brainch-chat' from claims
                       where id = (select (r->'claims'->0->>'id')::uuid from chat_out)),
  'the pending claim records the chat agent as its writer');
select pg_temp.check((select (public.inbox_cards(5)->0->>'writer') = 'Brainch chat'),
  'the Inbox card says Brainch chat wrote it');

-- Auto-add on: chat writes land, as for any agent
select public.set_auto_add(true);
select pg_temp.as_('77777777-7777-7777-7777-777777777777', 'chat');
truncate chat_out;
insert into chat_out select public.propose(
  '{"kind":"chat","body":"Wren lives near the river.","confidence":"confirmed","sensitivity":"normal"}',
  '[{"entity":"Wren","predicate":"note","value":"lives near the river","text":"Wren lives near the river.","quote":"Wren lives near the river."}]',
  'brainch-chat');
select pg_temp.check((select r->>'routed' = 'landed' from chat_out), 'with Auto-add on, chat proposals land');
select pg_temp.as_('77777777-7777-7777-7777-777777777777');
select public.set_auto_add(false);

-- ===== 3. A's conversation ===================================================
insert into chat_conversations (id, title) values ('c0c0c0c0-0000-4000-8000-000000000001', 'Bees');
-- messages and attachments are written by the chat function (service role) since the lockdown
reset role;
insert into chat_messages (id, conversation_id, owner_id, role, text, api_json)
values ('c0c0c0c0-0000-4000-8000-000000000002', 'c0c0c0c0-0000-4000-8000-000000000001', '77777777-7777-7777-7777-777777777777', 'user', 'What does Wren do?', '[{"type":"text","text":"What does Wren do?"}]');
insert into chat_attachments (owner_id, conversation_id, message_id, type, summary, body, sensitivity)
values ('77777777-7777-7777-7777-777777777777', 'c0c0c0c0-0000-4000-8000-000000000001', 'c0c0c0c0-0000-4000-8000-000000000002', 'photo', 'Hives in a garden.', 'Hives in a garden.', 'private');
set role authenticated;

select pg_temp.check((select count(*) = 1 from chat_conversations), 'A sees their conversation');
select pg_temp.check((select owner_id = '77777777-7777-7777-7777-777777777777' from chat_conversations),
  'a new conversation belongs to the caller');
select pg_temp.check(public.chat_claim_turn('c0c0c0c0-0000-4000-8000-000000000001', 60), 'A can start a turn');
select pg_temp.check(not public.chat_claim_turn('c0c0c0c0-0000-4000-8000-000000000001', 60), 'a second turn waits for the first');
select public.chat_release_turn('c0c0c0c0-0000-4000-8000-000000000001');
select pg_temp.check(public.chat_claim_turn('c0c0c0c0-0000-4000-8000-000000000001', 60), 'after release a new turn can start');
select public.chat_release_turn('c0c0c0c0-0000-4000-8000-000000000001');

-- ===== 4. no agent reads chats ===============================================
select pg_temp.as_('77777777-7777-7777-7777-777777777777', 'chat');
select pg_temp.check((select count(*) = 0 from chat_conversations) and (select count(*) = 0 from chat_messages)
                     and (select count(*) = 0 from chat_attachments),
  'the chat agent session cannot read conversations, messages or attachments');
select pg_temp.expect_error(format($$insert into chat_messages (conversation_id, role, api_json) values (%L, 'assistant', '[]')$$, 'c0c0c0c0-0000-4000-8000-000000000001'),
  '%permission denied%');

select pg_temp.as_('77777777-7777-7777-7777-777777777777', 'dddddddd-dddd-dddd-dddd-dddddddddddd');
select pg_temp.check((select count(*) = 0 from chat_conversations) and (select count(*) = 0 from chat_messages)
                     and (select count(*) = 0 from chat_attachments),
  'an OAuth agent (Claude) cannot read the user''s chats');
select pg_temp.check(public.current_actor() = 'agent:dddddddd-dddd-dddd-dddd-dddddddddddd',
  'an OAuth agent keeps its own actor even if it also sent the header');

-- ===== 5. two-user isolation =================================================
select pg_temp.as_('88888888-8888-8888-8888-888888888888');
select pg_temp.check((select count(*) = 0 from chat_conversations) and (select count(*) = 0 from chat_messages)
                     and (select count(*) = 0 from chat_attachments),
  'B sees none of A''s conversations, messages or attachments');
select pg_temp.check(pg_temp.affected($$update chat_conversations set title = 'mine' where id = 'c0c0c0c0-0000-4000-8000-000000000001'$$) = 0,
  'B cannot rename A''s conversation');
select pg_temp.check(pg_temp.affected($$delete from chat_messages where conversation_id = 'c0c0c0c0-0000-4000-8000-000000000001'$$) = 0,
  'B cannot delete A''s messages');
select pg_temp.expect_error(format($$insert into chat_messages (conversation_id, role, api_json) values (%L, 'user', '[]')$$, 'c0c0c0c0-0000-4000-8000-000000000001'),
  '%permission denied%');
select pg_temp.expect_error(format($$insert into chat_attachments (conversation_id, type, summary, body) values (%L, 'file', 'x', 'x')$$, 'c0c0c0c0-0000-4000-8000-000000000001'),
  '%permission denied%');
select pg_temp.expect_error($$insert into chat_conversations (owner_id, title) values ('77777777-7777-7777-7777-777777777777', 'forged')$$,
  '%row-level security%');
select pg_temp.check(not public.chat_claim_turn('c0c0c0c0-0000-4000-8000-000000000001', 60), 'B cannot claim a turn in A''s conversation');

select pg_temp.as_('88888888-8888-8888-8888-888888888888', 'chat');
select pg_temp.check((select count(*) = 0 from claims), 'B''s chat agent sees none of A''s memories');

-- ===== 6. A deletes a conversation, then the account =========================
select pg_temp.as_('77777777-7777-7777-7777-777777777777');
select pg_temp.check((select title = 'Bees' from chat_conversations where id = 'c0c0c0c0-0000-4000-8000-000000000001'), 'A''s conversation is untouched by B');
delete from chat_conversations where id = 'c0c0c0c0-0000-4000-8000-000000000001';
select pg_temp.check((select count(*) = 0 from chat_messages) and (select count(*) = 0 from chat_attachments),
  'deleting a conversation deletes its messages and attachments');

insert into chat_conversations (title) values ('Another');
select public.delete_account('delete everything');
reset role;
select pg_temp.check((select count(*) = 0 from chat_conversations
                       where owner_id = '77777777-7777-7777-7777-777777777777'),
  'Delete everything removes the user''s chats too');

delete from auth.users where id = '88888888-8888-8888-8888-888888888888';
