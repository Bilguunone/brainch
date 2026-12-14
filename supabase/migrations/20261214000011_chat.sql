-- In-app chat: conversations with an agent that answers from your memories and proposes new ones.
--
-- 1. The chat agent is an agent. The `chat` edge function reads and writes memories with the
--    user's own session plus the header `x-brainch-agent: chat`. That header can only ever make a
--    caller MORE restricted (agent ceiling, Inbox routing, no review), so a client that sends it
--    itself gains nothing. OAuth client tokens are still agents whatever headers they send.
-- 2. Conversations, messages and attachments: owner-only, and never readable by agents, because a
--    conversation can hold anything the user typed or attached, Private attachments included.
-- 3. Attachments keep the summary (and full text only if the user chose to send it), so a memory
--    proposed from one can quote it and name it as its source, with the attachment's own
--    Shared/Private marker as the floor for the memory's sensitivity.

-- ===== 1. the in-app agent ==================================================
create or replace function public.chat_agent_header() returns text
language sql stable as $$
  select nullif(trim(coalesce(
           nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-brainch-agent', '')), '')
$$;

create or replace function public.caller_is_agent() returns boolean
language sql stable as $$
  select coalesce(auth.jwt() ->> 'client_id', '') <> '' or public.chat_agent_header() is not null
$$;

create or replace function public.current_actor() returns text
language sql stable as $$
  select case
    when coalesce(auth.jwt() ->> 'client_id', '') <> '' then 'agent:' || (auth.jwt() ->> 'client_id')
    when public.chat_agent_header() is not null then 'agent:brainch-chat'
    else 'user' end
$$;

create or replace function public.actor_label(p_actor text, p_client text) returns text
language plpgsql stable security definer set search_path = public as $$
declare v_name text;
begin
  if p_actor = 'agent:brainch-chat' then
    return 'Brainch chat';
  elsif p_actor like 'agent:%' then
    begin
      execute 'select client_name from auth.oauth_clients where id::text = $1'
         into v_name using substr(p_actor, 7);
    exception when others then v_name := null;   -- no OAuth server (tests) or a bad id
    end;
    return coalesce(nullif(trim(v_name), ''), 'An agent');
  elsif p_actor like 'importer:%' or coalesce(p_client, '') ilike '%import%' then
    return 'Import';
  end if;
  return 'You';
end $$;

grant execute on function public.chat_agent_header() to authenticated;

-- ===== 2. conversations and messages ========================================
create table public.chat_conversations (
  id              uuid primary key default gen_random_uuid(),
  owner_id        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title           text not null default 'New chat' check (length(title) between 1 and 200),
  busy_until      timestamptz,            -- one turn at a time per conversation
  created_at      timestamptz not null default now(),
  last_message_at timestamptz not null default now()
);
create index chat_conversations_owner on public.chat_conversations (owner_id, last_message_at desc);

create table public.chat_messages (
  id              uuid primary key default gen_random_uuid(),
  seq             bigint generated always as identity,
  conversation_id uuid not null references public.chat_conversations(id) on delete cascade,
  owner_id        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  role            text not null check (role in ('user', 'assistant')),
  text            text not null default '',             -- what the app shows
  -- The exact Claude API messages this row contributes, as JSON text (not jsonb, which reorders
  -- keys): user rows hold one content array, assistant rows an array of messages (the tool loop).
  -- Replaying them byte for byte keeps the prompt cache warm and thinking blocks valid.
  api_json        text not null,
  attachments     jsonb not null default '[]',          -- user rows: [{id,type,title,private}]
  tools           jsonb not null default '[]',          -- assistant rows: [{name,label,ok}]
  memories        jsonb not null default '[]',          -- assistant rows: propose results
  status          text not null default 'complete' check (status in ('complete', 'stopped', 'error')),
  model           text,
  usage           jsonb,
  created_at      timestamptz not null default now()
);
create index chat_messages_conversation on public.chat_messages (conversation_id, seq);

create table public.chat_attachments (
  id              uuid primary key default gen_random_uuid(),
  owner_id        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  conversation_id uuid not null references public.chat_conversations(id) on delete cascade,
  message_id      uuid references public.chat_messages(id) on delete cascade,
  type            text not null check (type in ('memory', 'topic', 'source', 'link', 'file', 'photo', 'connector')),
  ref_id          uuid,                   -- claim, entity or source id for memory / topic / source
  title           text,
  url             text,
  provider        text,                   -- connector name, e.g. Calendar
  summary         text not null check (length(summary) between 1 and 8000),
  body            text not null check (length(body) between 1 and 60000),  -- what a memory may quote
  -- Shared = normal. Anything else is Private, and every memory quoting this attachment is at
  -- least this sensitive (the engine never lets a claim be less sensitive than its source).
  sensitivity     text not null default 'normal'
                  check (sensitivity in ('normal','private','financial','health','intimate')),
  created_at      timestamptz not null default now()
);
create index chat_attachments_conversation on public.chat_attachments (conversation_id, created_at);

alter table public.chat_conversations enable row level security;
alter table public.chat_messages      enable row level security;
alter table public.chat_attachments   enable row level security;

-- Owner only, and never an agent (OAuth token or the chat header).
create policy chat_own on public.chat_conversations for all to authenticated
  using (owner_id = auth.uid() and not public.caller_is_agent())
  with check (owner_id = auth.uid() and not public.caller_is_agent());
create policy chat_own on public.chat_messages for all to authenticated
  using (owner_id = auth.uid() and not public.caller_is_agent())
  with check (owner_id = auth.uid() and not public.caller_is_agent()
              and exists (select 1 from public.chat_conversations c
                           where c.id = conversation_id and c.owner_id = auth.uid()));
create policy chat_own on public.chat_attachments for all to authenticated
  using (owner_id = auth.uid() and not public.caller_is_agent())
  with check (owner_id = auth.uid() and not public.caller_is_agent()
              and exists (select 1 from public.chat_conversations c
                           where c.id = conversation_id and c.owner_id = auth.uid()));

revoke all on public.chat_conversations, public.chat_messages, public.chat_attachments from anon;
grant select, insert, update, delete on public.chat_conversations, public.chat_messages,
  public.chat_attachments to authenticated;

-- Claims one turn on a conversation for up to p_seconds. False when another turn holds it.
create or replace function public.chat_claim_turn(p_conversation uuid, p_seconds int default 180)
returns boolean
language sql security invoker set search_path = public as $$
  with u as (
    update chat_conversations
       set busy_until = now() + make_interval(secs => least(greatest(p_seconds, 10), 600)),
           last_message_at = now()
     where id = p_conversation and owner_id = auth.uid()
       and (busy_until is null or busy_until < now())
    returning 1)
  select exists (select 1 from u)
$$;

create or replace function public.chat_release_turn(p_conversation uuid) returns void
language sql security invoker set search_path = public as $$
  update chat_conversations set busy_until = null where id = p_conversation and owner_id = auth.uid()
$$;

revoke execute on function public.chat_claim_turn(uuid, int) from public, anon;
revoke execute on function public.chat_release_turn(uuid)    from public, anon;
grant  execute on function public.chat_claim_turn(uuid, int) to authenticated;
grant  execute on function public.chat_release_turn(uuid)    to authenticated;
