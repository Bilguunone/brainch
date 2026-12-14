-- Chat, part 4:
--   * Stop is explicit. A dropped connection no longer ends a reply (the server finishes it and the
--     app picks it up by request id); chat_stop() is how the app's Stop button ends one.
--   * Taking an attachment back scrubs it. Deleting an attachment, or retiring the memory it
--     points to, clears the stored copy and replaces its block in the model's transcript, so later
--     turns never see it again.

alter table public.chat_conversations add column stop_requested_at timestamptz;
alter table public.chat_attachments add column revoked_at timestamptz;

-- Stop the reply that's running in one of the caller's conversations. Returns false when nothing
-- is running. The chat function checks this about once a second.
create or replace function public.chat_stop(p_conversation uuid) returns boolean
language sql security invoker set search_path = public as $$
  with s as (
    update chat_conversations set stop_requested_at = now()
     where id = p_conversation and busy_until > now() and not public.caller_is_agent()
    returning 1)
  select exists (select 1 from s)
$$;
revoke execute on function public.chat_stop(uuid) from public, anon;
grant  execute on function public.chat_stop(uuid) to authenticated;

-- Replace one attachment's block in its message's transcript and mark it removed for the app.
-- api_json is JSON text, so quotes in it are \" and newlines \n; an attachment body can't contain
-- "</attachment>" (the chat function defangs it), so the shortest match is exactly that block.
create or replace function public.chat_scrub_attachment(p_message uuid, p_attachment uuid) returns void
language sql security definer set search_path = public as $$
  update chat_messages
     set api_json = regexp_replace(api_json,
           '<attachment id=\\"' || p_attachment::text || '\\".*?</attachment>',
           '<attachment id=\\"' || p_attachment::text || '\\" removed=\\"true\\">The user removed this attachment.</attachment>',
           'g'),
         attachments = coalesce((select jsonb_agg(case when e->>'id' = p_attachment::text then e || '{"removed":true}' else e end order by o)
                                   from jsonb_array_elements(attachments) with ordinality t(e, o)), attachments)
   where id = p_message
$$;
revoke execute on function public.chat_scrub_attachment(uuid, uuid) from public, anon, authenticated;

create or replace function public.chat_attachment_deleted() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.chat_scrub_attachment(old.message_id, old.id);
  return old;
end $$;
create trigger chat_attachment_deleted after delete on public.chat_attachments
  for each row execute function public.chat_attachment_deleted();

-- A retired, rejected or replaced memory takes its attachments with it.
create or replace function public.chat_claim_revoked() returns trigger
language plpgsql security definer set search_path = public as $$
declare a record;
begin
  for a in update chat_attachments
              set body = 'Removed by the user.', summary = 'Removed by the user.', revoked_at = now()
            where type = 'memory' and ref_id = new.id and revoked_at is null
           returning id, message_id loop
    perform public.chat_scrub_attachment(a.message_id, a.id);
  end loop;
  return new;
end $$;
create trigger chat_claim_revoked after update of status on public.claims
  for each row when (old.status in ('active', 'pending') and new.status not in ('active', 'pending'))
  execute function public.chat_claim_revoked();

-- A removed attachment can't be cited any more either.
create or replace function public.chat_attached_claim(p_conversation uuid, p_claim uuid) returns boolean
language sql stable security invoker set search_path = public as $$
  select exists (select 1 from chat_attachments a
                  where a.conversation_id = p_conversation and a.type = 'memory' and a.ref_id = p_claim
                    and a.revoked_at is null)
$$;
