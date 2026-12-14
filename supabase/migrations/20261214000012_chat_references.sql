-- Chat, part 2 (additive, safe to apply before the new chat function is deployed):
--   * references: the evidence the model cited for an answer, and the ids it looked at
--   * actions: navigation suggestions for the app (open a topic, review the Inbox)
--   * request ids for idempotent sends, reply_to / replaced_by for safe regenerate
--   * chat_history(): the read the app uses, with references re-checked on every read
-- Part 3 (20261214000013) locks the raw transcript away from clients once the new function is live.

alter table public.chat_messages
  add column request_id  uuid,                                   -- client idempotency key
  add column reply_to    uuid references public.chat_messages(id) on delete cascade,  -- assistant -> user row
  add column replaced_by uuid references public.chat_messages(id) on delete set null, -- regenerated away
  add column "references" jsonb not null default '{"entities":[],"claims":[]}',
  add column retrieved   jsonb not null default '{"entities":[],"claims":[]}',  -- server only
  add column actions     jsonb not null default '[]',
  add column wrote       jsonb not null default '[]',   -- server only, on user rows: memories saved
                                                        -- while answering it (blocks a second save)
  add column error_code  text;

-- One request id per user, across sends (user rows) and regenerates (assistant rows).
create unique index chat_messages_request on public.chat_messages (owner_id, request_id) where request_id is not null;
create index chat_messages_reply_to on public.chat_messages (reply_to) where reply_to is not null;

-- A memory the user explicitly attached in this conversation (the only way a Private memory can
-- be cited).
create or replace function public.chat_attached_claim(p_conversation uuid, p_claim uuid) returns boolean
language sql stable security invoker set search_path = public as $$
  select exists (select 1 from chat_attachments a
                  where a.conversation_id = p_conversation and a.type = 'memory' and a.ref_id = p_claim)
$$;

-- References as they stand now: claims still current and either Shared or explicitly attached,
-- entities not merged away and Shared. Anything retracted, superseded, made Private or deleted
-- since the answer drops out. Order is kept.
create or replace function public.chat_live_references(p_conversation uuid, p_refs jsonb) returns jsonb
language sql stable security invoker set search_path = public as $$
  select jsonb_build_object(
    'entities', coalesce((
      select jsonb_agg(jsonb_build_object('id', e.id) order by r.ord)
        from jsonb_array_elements(coalesce(p_refs->'entities', '[]')) with ordinality r(v, ord)
        join entities e on e.id = (r.v->>'id')::uuid
       where e.merged_into is null and e.sensitivity = 'normal'), '[]'),
    'claims', coalesce((
      select jsonb_agg(jsonb_build_object('id', c.id, 'entity_id', c.entity_id) order by r.ord)
        from jsonb_array_elements(coalesce(p_refs->'claims', '[]')) with ordinality r(v, ord)
        join claims c on c.id = (r.v->>'id')::uuid
       where c.status in ('active', 'pending')
         and (c.sensitivity = 'normal' or public.chat_attached_claim(p_conversation, c.id))), '[]'))
$$;

create or replace function public.chat_live_actions(p_actions jsonb) returns jsonb
language sql stable security invoker set search_path = public as $$
  select coalesce(jsonb_agg(a.v order by a.ord), '[]')
    from jsonb_array_elements(coalesce(p_actions, '[]')) with ordinality a(v, ord)
   where (a.v->>'type' = 'review_inbox')
      or (a.v->>'type' = 'open_topic' and exists (
            select 1 from entities e
             where e.id = (a.v->>'entity_id')::uuid and e.merged_into is null and e.sensitivity = 'normal'))
$$;

-- The app's history read: newest page first in, oldest-first out. Replaced (regenerated) replies
-- are left out. No transcript, no tool output, no reasoning.
create or replace function public.chat_history(p_conversation uuid, p_limit int default 100, p_before_seq bigint default null)
returns jsonb
language sql stable security invoker set search_path = public as $$
  select coalesce(jsonb_agg(x order by (x->>'seq')::bigint), '[]')
    from (select jsonb_build_object(
                   'id', m.id, 'seq', m.seq, 'role', m.role, 'text', m.text, 'status', m.status,
                   'request_id', m.request_id, 'reply_to', m.reply_to,
                   'attachments', m.attachments, 'tools', m.tools, 'memories', m.memories,
                   'references', public.chat_live_references(m.conversation_id, m."references"),
                   'actions', public.chat_live_actions(m.actions),
                   'error_code', m.error_code, 'created_at', m.created_at) as x
            from chat_messages m
           where m.conversation_id = p_conversation and m.replaced_by is null
             and (p_before_seq is null or m.seq < p_before_seq)
           order by m.seq desc
           limit least(greatest(coalesce(p_limit, 100), 1), 200)) s
$$;

revoke execute on function public.chat_attached_claim(uuid, uuid)         from public, anon;
revoke execute on function public.chat_live_references(uuid, jsonb)       from public, anon;
revoke execute on function public.chat_live_actions(jsonb)                from public, anon;
revoke execute on function public.chat_history(uuid, int, bigint)         from public, anon;
grant  execute on function public.chat_attached_claim(uuid, uuid)         to authenticated;
grant  execute on function public.chat_live_references(uuid, jsonb)       to authenticated;
grant  execute on function public.chat_live_actions(jsonb)                to authenticated;
grant  execute on function public.chat_history(uuid, int, bigint)         to authenticated;
