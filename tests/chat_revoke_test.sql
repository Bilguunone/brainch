-- Chat Stop and attachment revocation: chat_stop only stops the caller's running reply, and taking
-- an attachment back (deleting it, or retiring the memory it points to) scrubs its stored copy and
-- its block in the model's transcript. Fictional data only (public repo).

\set ON_ERROR_STOP 1

create function pg_temp.check(p_ok boolean, p_what text) returns void language plpgsql as $$
begin
  if not coalesce(p_ok, false) then raise exception 'FAILED: %', p_what; end if;
  raise notice 'ok: %', p_what;
end $$;

create function pg_temp.as_(p_sub text) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', jsonb_build_object('sub', p_sub, 'role', 'authenticated')::text, false);
  perform set_config('request.headers', '{}', false);
end $$;

insert into auth.users values ('6a6a6a6a-0000-4000-8000-00000000000a'), ('6b6b6b6b-0000-4000-8000-00000000000b');

set role authenticated;
select pg_temp.as_('6a6a6a6a-0000-4000-8000-00000000000a');
select public.propose('{"body":"Ash is my partner.","confidence":"confirmed","sensitivity":"intimate"}',
  '[{"entity":{"name":"Ash","kind":"person"},"predicate":"note","value":"partner","text":"Ash is my partner.","quote":"Ash is my partner."}]', 'app');
reset role;

create temp table ids as select
  (select id from claims where text = 'Ash is my partner.') as ash,
  'd1d1d1d1-0000-4000-8000-000000000001'::uuid as conv,
  'd1d1d1d1-0000-4000-8000-000000000011'::uuid as msg,
  'd1d1d1d1-0000-4000-8000-000000000021'::uuid as att_mem,
  'd1d1d1d1-0000-4000-8000-000000000022'::uuid as att_link;
grant select on ids to authenticated;

-- what the chat function stores for a message with two attachments
insert into chat_conversations (id, owner_id, title) select conv, '6a6a6a6a-0000-4000-8000-00000000000a', 'Ash' from ids;
insert into chat_messages (id, conversation_id, owner_id, role, text, api_json, attachments)
  select msg, conv, '6a6a6a6a-0000-4000-8000-00000000000a', 'user', 'Thoughts?',
    jsonb_build_array(
      jsonb_build_object('type', 'text', 'text', E'<context>Today is 2026-12-14.</context>\n'
        || '<attachment id="' || att_mem || E'" type="memory" title="Ash > friends" visibility="private" content="summary">\nAsh: Ash is my partner.\n</attachment>\n'
        || '<attachment id="' || att_link || E'" type="link" url="https://example.com" visibility="shared" content="summary">\nA bakery.\n</attachment>'),
      jsonb_build_object('type', 'text', 'text', 'Thoughts?'))::text,
    jsonb_build_array(jsonb_build_object('id', att_mem, 'type', 'memory', 'private', true),
                      jsonb_build_object('id', att_link, 'type', 'link', 'private', false))
  from ids;
insert into chat_attachments (id, owner_id, conversation_id, message_id, type, ref_id, title, summary, body, sensitivity)
  select att_mem, '6a6a6a6a-0000-4000-8000-00000000000a', conv, msg, 'memory', ash, 'Ash', 'Ash: Ash is my partner.', 'Ash: Ash is my partner.', 'intimate' from ids;
insert into chat_attachments (id, owner_id, conversation_id, message_id, type, title, summary, body, sensitivity)
  select att_link, '6a6a6a6a-0000-4000-8000-00000000000a', conv, msg, 'link', 'Bakery', 'A bakery.', 'A bakery.', 'normal' from ids;

-- ===== 1. Stop ===============================================================
set role authenticated;
select pg_temp.as_('6a6a6a6a-0000-4000-8000-00000000000a');
select pg_temp.check((select not public.chat_stop(conv) from ids), 'Stop with nothing running does nothing');
select public.chat_claim_turn((select conv from ids), 60);
select pg_temp.as_('6b6b6b6b-0000-4000-8000-00000000000b');
select pg_temp.check((select not public.chat_stop(conv) from ids), 'another user can''t stop A''s reply');
select pg_temp.as_('6a6a6a6a-0000-4000-8000-00000000000a');
select pg_temp.check((select public.chat_stop(conv) from ids), 'A stops the running reply');
select pg_temp.check((select stop_requested_at is not null from chat_conversations where id = (select conv from ids)), 'the stop is recorded for the function to see');
select public.chat_release_turn((select conv from ids));

-- ===== 2. retiring the attached memory scrubs it =============================
reset role;
update claims set status = 'retracted' where id = (select ash from ids);
select pg_temp.check((select revoked_at is not null and body = 'Removed by the user.' and summary = 'Removed by the user.'
                        from chat_attachments where id = (select att_mem from ids)), 'the stored copy is cleared');
select pg_temp.check((select api_json not like '%Ash is my partner%' from chat_messages where id = (select msg from ids)),
  'the memory''s words are gone from the transcript');
select pg_temp.check((select api_json like '%' || att_mem || '\\" removed=\\"true\\">The user removed this attachment.</attachment>%' from chat_messages, ids where id = msg),
  'its block says it was removed');
select pg_temp.check((select api_json like '%A bakery.%' from chat_messages where id = (select msg from ids)), 'the other attachment is untouched');
select pg_temp.check((select api_json::jsonb is not null from chat_messages where id = (select msg from ids)), 'the transcript is still valid JSON');
select pg_temp.check((select (attachments->0->>'removed')::boolean and attachments->1->'removed' is null from chat_messages where id = (select msg from ids)),
  'history marks the attachment removed');
set role authenticated;
select pg_temp.as_('6a6a6a6a-0000-4000-8000-00000000000a');
select pg_temp.check((select not public.chat_attached_claim(conv, ash) from ids), 'a removed attachment grants nothing');

-- ===== 3. deleting an attachment scrubs it ===================================
select pg_temp.as_('6b6b6b6b-0000-4000-8000-00000000000b');
delete from chat_attachments where id = (select att_link from ids);
reset role;
select pg_temp.check((select count(*) = 1 from chat_attachments where id = (select att_link from ids)), 'another user can''t delete A''s attachment');
set role authenticated;
select pg_temp.as_('6a6a6a6a-0000-4000-8000-00000000000a');
delete from chat_attachments where id = (select att_link from ids);
reset role;
select pg_temp.check((select api_json not like '%A bakery.%' and (attachments->1->>'removed')::boolean from chat_messages where id = (select msg from ids)),
  'A deletes the link attachment and it leaves the transcript');
select pg_temp.check((select api_json::jsonb->1->>'text' = 'Thoughts?' from chat_messages where id = (select msg from ids)),
  'the user''s own words stay');

delete from auth.users where id in ('6a6a6a6a-0000-4000-8000-00000000000a', '6b6b6b6b-0000-4000-8000-00000000000b');
