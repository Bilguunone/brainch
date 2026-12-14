-- Projects as the spine of work context, and retrieval that can connect a cause to an effect.
--
-- 1. Project items. Decided / Hypothesis / Open / Not now / Next are claims about a project, so they
--    get versions, the Inbox, history, search and aging for free. Moving an item between statuses
--    ("the hypothesis is now decided", "we cut it") is a supersede across those predicates, so one
--    lineage holds the whole story and "why did we change X" is its history. Lessons are claims too.
-- 2. Project locators: a repo or folder points at a project, so an agent can find "the project I'm
--    in" from where it runs. Learned the first time an agent logs work with a project name.
-- 3. Work log: append-only notes of what an agent did and why, per project. Lands directly (not the
--    Inbox), never shows up as a memory or in search. Handoffs: the latest "where things stand"
--    per project, written by an agent at the end of a session; earlier versions are kept for undo.
-- 4. Save-time enrichment: claims.affects lists what a memory could affect ("desk posture, back"),
--    so "why does my back hurt" can find the keyboard purchase. Written by the edge functions.
-- 5. what_changed: what started, stopped or changed before a date, ranked by relevance.

-- ===== 1. project items ======================================================
insert into public.predicates
  (key, label, subject_kinds, value_type, object_kinds, enum_values, cardinality, stale_after, min_sensitivity)
values
  ('hypothesis',    'hypothesis',        '{project}',      'text', null, null, 'many', '45 days', 'normal'),
  ('open_question', 'open question',     '{self,project}', 'text', null, null, 'many', '30 days', 'normal'),
  ('not_now',       'not now',           '{project}',      'text', null, null, 'many', null,      'normal'),
  ('next_step',     'next step',         '{project}',      'text', null, null, 'many', '21 days', 'normal'),
  ('lesson',        'lesson learned',    '{self,project}', 'text', null, null, 'many', null,      'normal'),
  ('wonders',       'wonders about',     '{self}',         'text', null, null, 'many', '90 days', 'normal')
on conflict (key) do nothing;

-- The statuses one project item moves through. A supersede may change the predicate within this set.
create or replace function public.is_project_item(p_key text) returns boolean
language sql immutable as $$
  select p_key in ('decided', 'hypothesis', 'open_question', 'not_now', 'next_step')
$$;

-- Let a supersede move an item between project statuses (same entity, new predicate).
do $$
declare v_def text; v_new text;
begin
  v_def := pg_get_functiondef('public.propose_inner(jsonb, jsonb, text)'::regprocedure);
  v_new := replace(v_def,
    'if v_op = ''supersede'' and (v_entity <> t.entity_id or p.key <> t.predicate) then',
    'if v_op = ''supersede'' and (v_entity <> t.entity_id or (p.key <> t.predicate and not (public.is_project_item(p.key) and public.is_project_item(t.predicate)))) then');
  if v_new = v_def then raise exception 'propose_inner: supersede check not found'; end if;
  execute v_new;
end $$;

-- ===== 2. project locators ===================================================
-- "git@github.com:Ann/tern.git", "https://github.com/ann/tern" -> "github.com/ann/tern"
create or replace function public.normalize_repo(p text) returns text
language sql immutable as $$
  select nullif(regexp_replace(regexp_replace(regexp_replace(regexp_replace(lower(trim(coalesce(p, ''))),
           '^(https?://|ssh://|git://)', ''), '^[^@/]+@', ''), '\.git/?$', ''), '[:/]+', '/', 'g'), '')
$$;

create or replace function public.normalize_folder(p text) returns text
language sql immutable as $$
  select nullif(regexp_replace(lower(trim(coalesce(p, ''))), '/+$', ''), '')
$$;

-- "Brainch-app", "brainch app" and "BrainchApp" all compare equal.
create or replace function public.loose_name(p text) returns text
language sql immutable as $$
  select regexp_replace(lower(coalesce(p, '')), '[^[:alnum:]]', '', 'g')
$$;

create table public.project_locators (
  owner_id   uuid not null references auth.users(id) on delete cascade,
  project_id uuid not null references public.entities(id) on delete cascade,
  kind       text not null check (kind in ('repo', 'folder')),
  value      text not null check (length(value) between 1 and 300),
  added_by   text not null,
  at         timestamptz not null default now(),
  primary key (owner_id, kind, value)
);
create index project_locators_project on public.project_locators (project_id);

-- Finds the caller's project by name/alias/id, then by repo, then by folder (deepest match), then by
-- the repo's or folder's last segment matching a project name. Read-only; respects what the caller sees.
create or replace function public.find_project(p_project text default null, p_repo text default null, p_folder text default null)
returns table (project_id uuid, matched_by text, candidates jsonb)
language plpgsql stable set search_path = public as $$
declare
  v_owner uuid := auth.uid(); v_repo text := public.normalize_repo(p_repo); v_folder text := public.normalize_folder(p_folder);
  v_ids uuid[]; v_tail text;
begin
  if nullif(trim(coalesce(p_project, '')), '') is not null then
    if p_project ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      select array_agg(e.id) into v_ids from entities e
       where e.id = p_project::uuid and e.owner_id = v_owner and e.kind = 'project' and e.merged_into is null;
    else
      select array_agg(e.id) into v_ids from entities e
       where e.owner_id = v_owner and e.kind = 'project' and e.merged_into is null
         and (public.loose_name(e.name) = public.loose_name(p_project)
              or exists (select 1 from unnest(e.aliases) a where public.loose_name(a) = public.loose_name(p_project)));
    end if;
    if cardinality(v_ids) = 1 then return query select v_ids[1], 'name'::text, null::jsonb; return; end if;
    if cardinality(v_ids) > 1 then
      return query select null::uuid, 'ambiguous'::text,
        (select jsonb_agg(jsonb_build_object('id', e.id, 'name', e.name)) from entities e where e.id = any (v_ids));
      return;
    end if;
  end if;

  if v_repo is not null then
    select array_agg(l.project_id) into v_ids from project_locators l join entities e on e.id = l.project_id
     where l.owner_id = v_owner and l.kind = 'repo' and l.value = v_repo and e.merged_into is null;
    if cardinality(v_ids) >= 1 then return query select v_ids[1], 'repo'::text, null::jsonb; return; end if;
  end if;

  if v_folder is not null then
    select array_agg(l.project_id order by length(l.value) desc) into v_ids
      from project_locators l join entities e on e.id = l.project_id
     where l.owner_id = v_owner and l.kind = 'folder' and e.merged_into is null
       and (v_folder = l.value or v_folder like l.value || '/%');
    if cardinality(v_ids) >= 1 then return query select v_ids[1], 'folder'::text, null::jsonb; return; end if;
  end if;

  foreach v_tail in array array_remove(array[
      regexp_replace(coalesce(v_repo, ''), '^.*/', ''), regexp_replace(coalesce(v_folder, ''), '^.*/', '')], '') loop
    select array_agg(e.id) into v_ids from entities e
     where e.owner_id = v_owner and e.kind = 'project' and e.merged_into is null
       and (public.loose_name(e.name) = public.loose_name(v_tail)
            or exists (select 1 from unnest(e.aliases) a where public.loose_name(a) = public.loose_name(v_tail)));
    if cardinality(v_ids) = 1 then return query select v_ids[1], 'repo or folder name'::text, null::jsonb; return; end if;
  end loop;

  return query select null::uuid, 'none'::text, null::jsonb;
end $$;

-- Internal: the project a write is about. Creates it when a name is given and nothing matches, and
-- learns the repo/folder it was used from (a locator already pointing elsewhere is left alone).
create or replace function public.project_for_write(p_project text, p_repo text, p_folder text)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_owner uuid := auth.uid(); v_actor text := public.current_actor(); v_id uuid; v_how text; v_cands jsonb; v_sens text;
begin
  select f.project_id, f.matched_by, f.candidates into v_id, v_how, v_cands
    from public.find_project(p_project, p_repo, p_folder) f;
  if v_how = 'ambiguous' then
    raise exception 'ambiguous project "%": pass its id. Candidates: %', p_project, v_cands;
  end if;
  if v_id is null then
    if nullif(trim(coalesce(p_project, '')), '') is null then
      raise exception 'no project matches this repo or folder: pass project (its name) to create or pick one';
    end if;
    if length(trim(p_project)) > 80 then raise exception 'project name is too long'; end if;
    v_id := public.resolve_entity(v_owner, jsonb_build_object('name', trim(p_project), 'kind', 'project'), v_actor, null, true, 'normal');
  end if;
  select sensitivity into v_sens from entities where id = v_id;
  if not public.caller_sees(v_sens) then raise exception 'project not found'; end if;

  if public.normalize_repo(p_repo) is not null then
    insert into project_locators (owner_id, project_id, kind, value, added_by)
    values (v_owner, v_id, 'repo', left(public.normalize_repo(p_repo), 300), v_actor) on conflict do nothing;
  end if;
  if public.normalize_folder(p_folder) is not null then
    insert into project_locators (owner_id, project_id, kind, value, added_by)
    values (v_owner, v_id, 'folder', left(public.normalize_folder(p_folder), 300), v_actor) on conflict do nothing;
  end if;
  return v_id;
end $$;

-- The user's own edit of where a project lives. Replaces all of its locators.
create or replace function public.set_project_locators(p_project uuid, p_repos text[] default '{}', p_folders text[] default '{}')
returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot edit project locations'; end if;
  if not exists (select 1 from entities where id = p_project and owner_id = auth.uid() and kind = 'project' and merged_into is null) then
    raise exception 'project not found';
  end if;
  delete from project_locators where project_id = p_project and owner_id = auth.uid();
  insert into project_locators (owner_id, project_id, kind, value, added_by)
  select auth.uid(), p_project, k, v, 'user' from (
    select 'repo' as k, public.normalize_repo(x) as v from unnest(coalesce(p_repos, '{}')) x
    union select 'folder', public.normalize_folder(x) from unnest(coalesce(p_folders, '{}')) x) s
   where v is not null
  on conflict (owner_id, kind, value) do update set project_id = excluded.project_id, added_by = 'user', at = now();
  return (select coalesce(jsonb_agg(jsonb_build_object('kind', kind, 'value', value) order by kind, value), '[]')
            from project_locators where project_id = p_project);
end $$;

-- ===== 3. work log and handoffs ==============================================
create table public.work_log (
  id         bigint generated always as identity primary key,
  owner_id   uuid not null references auth.users(id) on delete cascade,
  project_id uuid not null references public.entities(id) on delete cascade,
  at         timestamptz not null default now(),
  actor      text not null,
  client     text,
  kind       text not null check (kind in ('change', 'decision', 'attempt', 'fix', 'note', 'question')),
  text       text not null check (length(trim(text)) between 1 and 1000),
  why        text check (length(why) <= 1000),
  files      text[] not null default '{}',
  git        jsonb,
  session    text check (length(session) <= 100)
);
create index work_log_project_at on public.work_log (project_id, at desc);
create index work_log_owner_at on public.work_log (owner_id, at desc);

create table public.handoffs (
  id         bigint generated always as identity primary key,
  owner_id   uuid not null references auth.users(id) on delete cascade,
  project_id uuid not null references public.entities(id) on delete cascade,
  at         timestamptz not null default now(),
  actor      text not null,
  client     text,
  goal       text check (length(goal) <= 2000),
  state      text check (length(state) <= 4000),
  next       text check (length(next) <= 2000),
  open       text[] not null default '{}',
  git        jsonb,
  session    text check (length(session) <= 100),
  log_id     bigint,               -- newest work log entry when it was written: the log splits here
  undone_at  timestamptz
);
create index handoffs_project_live on public.handoffs (project_id, id desc) where undone_at is null;

-- Project rows follow their project's privacy: connectors only see Shared projects.
create or replace function public.caller_sees_project(p_project uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from entities e where e.id = p_project and e.owner_id = auth.uid() and public.caller_sees(e.sensitivity))
$$;

alter table public.project_locators enable row level security;
alter table public.work_log         enable row level security;
alter table public.handoffs         enable row level security;
create policy own_read on public.project_locators for select to authenticated
  using (owner_id = auth.uid() and public.caller_sees_project(project_id));
create policy own_read on public.work_log for select to authenticated
  using (owner_id = auth.uid() and public.caller_sees_project(project_id));
create policy own_read on public.handoffs for select to authenticated
  using (owner_id = auth.uid() and public.caller_sees_project(project_id));
revoke insert, update, delete on public.project_locators, public.work_log, public.handoffs from anon, authenticated;
grant select on public.project_locators, public.work_log, public.handoffs to authenticated;

-- A git pointer as agents send it: repo, branch, commit, dirty. Anything else is dropped.
create or replace function public.clean_git(p jsonb) returns jsonb
language sql immutable as $$
  select nullif(jsonb_strip_nulls(jsonb_build_object(
    'repo',   left(nullif(trim(p->>'repo'), ''), 300),
    'branch', left(nullif(trim(p->>'branch'), ''), 200),
    'commit', left(nullif(trim(p->>'commit'), ''), 64),
    'dirty',  case when jsonb_typeof(p->'dirty') = 'boolean' then p->'dirty' end)), '{}'::jsonb)
$$;

-- Appends work log entries. Entries that touch an off-limits topic are skipped, not saved.
create or replace function public.log_work(
  p_project text, p_entries jsonb, p_repo text default null, p_folder text default null,
  p_git jsonb default null, p_session text default null, p_client text default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_owner uuid := auth.uid(); v_actor text := public.current_actor(); v_agent boolean := public.caller_is_agent();
  v_project uuid; e jsonb; i int := 0; v_n int := 0; v_skipped jsonb := '[]'; v_hit text; v_kind text; v_git jsonb;
begin
  if v_owner is null then raise exception 'not authenticated'; end if;
  if jsonb_typeof(p_entries) <> 'array' or jsonb_array_length(p_entries) = 0 then raise exception 'entries must be a non-empty array'; end if;
  if jsonb_array_length(p_entries) > 50 then raise exception 'at most 50 entries per call'; end if;
  v_project := public.project_for_write(p_project, coalesce(p_repo, p_git->>'repo'), p_folder);
  v_git := public.clean_git(p_git);

  for e in select value from jsonb_array_elements(p_entries) loop
    i := i + 1;
    v_kind := coalesce(nullif(e->>'kind', ''), 'change');
    if v_kind not in ('change', 'decision', 'attempt', 'fix', 'note', 'question') then
      v_skipped := v_skipped || jsonb_build_object('index', i, 'reason', 'unknown kind "' || v_kind || '"'); continue;
    end if;
    if nullif(trim(coalesce(e->>'text', '')), '') is null then
      v_skipped := v_skipped || jsonb_build_object('index', i, 'reason', 'text is required'); continue;
    end if;
    if v_agent then
      v_hit := public.off_limits_hit(v_owner, concat_ws(' ', e->>'text', e->>'why'), null);
      if v_hit is not null then
        v_skipped := v_skipped || jsonb_build_object('index', i, 'reason', 'off_limits: "' || v_hit || '"'); continue;
      end if;
    end if;
    insert into work_log (owner_id, project_id, actor, client, kind, text, why, files, git, session)
    values (v_owner, v_project, v_actor, left(p_client, 60), v_kind, left(trim(e->>'text'), 1000),
            left(nullif(trim(e->>'why'), ''), 1000),
            coalesce(array(select left(f, 300) from jsonb_array_elements_text(
                     case when jsonb_typeof(e->'files') = 'array' then e->'files' else '[]' end) f limit 30), '{}'),
            coalesce(public.clean_git(e->'git'), v_git), left(nullif(trim(p_session), ''), 100));
    v_n := v_n + 1;
  end loop;

  -- keep the newest 5000 entries per project
  delete from work_log where project_id = v_project and id < (
    select id from work_log where project_id = v_project order by id desc offset 4999 limit 1);
  update entities set updated_at = now() where id = v_project;

  return jsonb_build_object('project', (select jsonb_build_object('id', id, 'name', name) from entities where id = v_project),
                            'logged', v_n, 'skipped', v_skipped);
end $$;

-- Writes the latest handoff for a project. Lands directly: it's a work note, not a memory, and the
-- user can undo it. Fields that touch an off-limits topic make the whole handoff skip.
create or replace function public.save_handoff(
  p_project text, p_handoff jsonb, p_repo text default null, p_folder text default null,
  p_git jsonb default null, p_session text default null, p_client text default null
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_owner uuid := auth.uid(); v_actor text := public.current_actor(); v_project uuid; v_hit text; v_open text[]; v_id bigint;
begin
  if v_owner is null then raise exception 'not authenticated'; end if;
  if jsonb_typeof(p_handoff) <> 'object' then raise exception 'handoff must be an object'; end if;
  if nullif(trim(coalesce(p_handoff->>'state', '')), '') is null and nullif(trim(coalesce(p_handoff->>'next', '')), '') is null then
    raise exception 'handoff needs at least state or next';
  end if;
  v_project := public.project_for_write(p_project, coalesce(p_repo, p_git->>'repo'), p_folder);
  v_open := coalesce(array(select left(trim(x), 300) from jsonb_array_elements_text(
              case when jsonb_typeof(p_handoff->'open') = 'array' then p_handoff->'open' else '[]' end) x
             where trim(x) <> '' limit 15), '{}');
  if public.caller_is_agent() then
    v_hit := public.off_limits_hit(v_owner, concat_ws(' ', p_handoff->>'goal', p_handoff->>'state', p_handoff->>'next',
                                                      array_to_string(v_open, ' ')), null);
    if v_hit is not null then
      return jsonb_build_object('saved', false, 'reason', 'off_limits: "' || v_hit || '". Leave that topic out and save again.');
    end if;
  end if;
  insert into handoffs (owner_id, project_id, actor, client, goal, state, next, open, git, session, log_id)
  values (v_owner, v_project, v_actor, left(p_client, 60),
          left(nullif(trim(p_handoff->>'goal'), ''), 2000), left(nullif(trim(p_handoff->>'state'), ''), 4000),
          left(nullif(trim(p_handoff->>'next'), ''), 2000), v_open,
          public.clean_git(coalesce(p_handoff->'git', p_git)), left(nullif(trim(p_session), ''), 100),
          (select max(id) from work_log where project_id = v_project))
  returning id into v_id;
  -- keep 20 versions per project for undo
  delete from handoffs where project_id = v_project and id < (
    select id from handoffs where project_id = v_project order by id desc offset 19 limit 1);
  update entities set updated_at = now() where id = v_project;
  return jsonb_build_object('saved', true, 'id', v_id,
                            'project', (select jsonb_build_object('id', id, 'name', name) from entities where id = v_project));
end $$;

-- Undo the latest handoff: the one before it becomes current again. The user's own app only.
create or replace function public.undo_handoff(p_project uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_id bigint;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot undo handoffs'; end if;
  select id into v_id from handoffs where project_id = p_project and owner_id = auth.uid() and undone_at is null
   order by id desc limit 1;
  if v_id is null then raise exception 'nothing to undo'; end if;
  update handoffs set undone_at = now() where id = v_id;
  return jsonb_build_object('undone', v_id, 'current', (
    select to_jsonb(h) - 'owner_id' from handoffs h where h.project_id = p_project and h.undone_at is null order by id desc limit 1));
end $$;

-- Delete work log entries (the user's own app only).
create or replace function public.delete_work_log(p_ids bigint[]) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot delete the work log'; end if;
  delete from work_log where owner_id = auth.uid() and id = any (coalesce(p_ids, '{}'));
  get diagnostics n = row_count;
  return n;
end $$;

-- The project's items by status, and its decision log: every add, move and drop with its reason.
-- Items are claims on the project itself or tagged to it.
create or replace function public.project_board(p_project uuid, p_log_limit int default 40) returns jsonb
language sql stable set search_path = public as $$
  with
  mine as (
    select c.*, public.is_current(c) as is_cur, public.last_confirmed(c) as lc from claims c
     where c.owner_id = auth.uid() and c.decided_at is not null
       and (c.entity_id = p_project
            or exists (select 1 from claim_contexts x where x.claim_id = c.id and x.project_id = p_project))
  ),
  why as (                       -- the reason given when each claim was proposed or decided
    select distinct on (ev.claim_id) ev.claim_id, ev.reason
      from events ev join mine m on m.id = ev.claim_id
     where ev.reason is not null and ev.op in ('propose', 'accept')
     order by ev.claim_id, ev.at
  ),
  cur as (
    select m.*, w.reason, p.stale_after
      from mine m join predicates p on p.key = m.predicate left join why w on w.claim_id = m.id
     where m.is_cur and m.status = 'active'
       and (public.is_project_item(m.predicate) or m.predicate in ('goal', 'constraint', 'status', 'lesson', 'deadline'))
  ),
  items as (
    select jsonb_build_object('id', c.id, 'status', c.predicate, 'text', c.text, 'since', c.decided_at::date,
             'reason', c.reason, 'confidence', c.confidence,
             'aging', c.stale_after is not null and (c.lc + c.stale_after)::date <= current_date) as j,
           c.predicate, c.decided_at
      from cur c
  ),
  steps as (                     -- decision log: lineages of project items, newest first
    select m.id, m.lineage_id, m.op, m.predicate, m.text, m.decided_at, w.reason,
           (select t.predicate from claims t where t.id = m.target_id) as from_status
      from mine m left join why w on w.claim_id = m.id
     where public.is_project_item(m.predicate)
  )
  select jsonb_build_object(
    'project', (select jsonb_build_object('id', e.id, 'name', e.name, 'line', public.line_summary(e.id), 'pinned_brief', e.pinned_brief)
                  from entities e where e.id = p_project),
    'decided',        coalesce((select jsonb_agg(j order by decided_at desc) from items where predicate = 'decided'), '[]'),
    'hypotheses',     coalesce((select jsonb_agg(j order by decided_at desc) from items where predicate = 'hypothesis'), '[]'),
    'open',           coalesce((select jsonb_agg(j order by decided_at)      from items where predicate = 'open_question'), '[]'),
    'next',           coalesce((select jsonb_agg(j order by decided_at)      from items where predicate = 'next_step'), '[]'),
    'not_now',        coalesce((select jsonb_agg(j order by decided_at desc) from items where predicate = 'not_now'), '[]'),
    'context',        coalesce((select jsonb_agg(j order by predicate, decided_at desc) from items
                                 where predicate in ('goal', 'constraint', 'status', 'lesson', 'deadline')), '[]'),
    'decision_log',   coalesce((select jsonb_agg(jsonb_build_object(
                         'on', s.decided_at::date, 'claim_id', s.id,
                         'change', case when s.op = 'retract' then 'dropped'
                                        when s.op = 'supersede' and s.from_status is distinct from s.predicate then 'moved'
                                        when s.op = 'supersede' then 'revised' else 'added' end,
                         'from', case when s.op = 'supersede' then s.from_status end,
                         'status', case when s.op = 'retract' then s.from_status else s.predicate end,
                         'text', s.text, 'reason', s.reason) order by s.decided_at desc)
                         from (select * from steps order by decided_at desc limit least(greatest(coalesce(p_log_limit, 40), 1), 200)) s), '[]')
  )
  where public.caller_sees_project(p_project)
$$;

-- Not-now guard: Not-now items in a project that look like this text (by meaning or by words).
create or replace function public.not_now_matches(p_project uuid, p_text text, p_embedding text default null, p_limit int default 3)
returns table (claim_id uuid, text text, reason text, since date, similarity float8)
language sql stable set search_path = public, extensions as $$
  select c.id, c.text,
         (select ev.reason from events ev where ev.claim_id = c.id and ev.reason is not null order by ev.at limit 1),
         c.decided_at::date,
         case when p_embedding is not null and c.embedding is not null then 1 - (c.embedding <=> p_embedding::vector) end
    from claims c
   where c.owner_id = auth.uid() and c.predicate = 'not_now' and c.status = 'active' and public.is_current(c)
     and (c.entity_id = p_project or exists (select 1 from claim_contexts x where x.claim_id = c.id and x.project_id = p_project))
     and ((p_embedding is not null and c.embedding is not null and 1 - (c.embedding <=> p_embedding::vector) >= 0.86)
          or (select count(*) from unnest(public.word_tokens(c.text)) t where t = any (public.word_tokens(p_text))) >= 3)
   order by 5 desc nulls last
   limit least(greatest(coalesce(p_limit, 3), 1), 10)
$$;

-- Everything an agent needs to pick a project up cold. Read-only, row-level security applies.
create or replace function public.resume_project(p_project text default null, p_repo text default null,
                                                 p_folder text default null, p_log_limit int default 30)
returns jsonb
language plpgsql stable set search_path = public as $$
declare
  v_id uuid; v_how text; v_cands jsonb; h handoffs; v_since bigint; v_lim int := least(greatest(coalesce(p_log_limit, 30), 1), 200);
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  select f.project_id, f.matched_by, f.candidates into v_id, v_how, v_cands from public.find_project(p_project, p_repo, p_folder) f;
  if v_id is null or not public.caller_sees_project(v_id) then
    return jsonb_build_object('found', false, 'matched_by', v_how, 'candidates', v_cands,
      'projects', (select public.list_projects(15)));
  end if;
  select * into h from handoffs where project_id = v_id and undone_at is null order by id desc limit 1;
  v_since := case when h.id is null then 0 else coalesce(h.log_id, 0) end;
  return jsonb_build_object(
    'found', true, 'matched_by', v_how,
    'board', public.project_board(v_id, 15),
    'handoff', case when h.id is null then null else jsonb_build_object(
                 'at', h.at, 'by', public.actor_label(h.actor, h.client), 'goal', h.goal, 'state', h.state,
                 'next', h.next, 'open', h.open, 'git', h.git) end,
    'log_since_handoff', coalesce((select jsonb_agg(to_jsonb(x) order by x.id) from (
        select w.id, w.at, public.actor_label(w.actor, w.client) as by, w.kind, w.text, w.why, w.files, w.git
          from work_log w where w.project_id = v_id and w.id > v_since order by w.id desc limit v_lim) x), '[]'),
    'log_before_handoff', case when h.id is null then '[]'::jsonb else coalesce((select jsonb_agg(to_jsonb(x) order by x.id) from (
        select w.id, w.at, public.actor_label(w.actor, w.client) as by, w.kind, w.text, w.why
          from work_log w where w.project_id = v_id and w.id <= v_since order by w.id desc limit 10) x), '[]') end,
    'git', coalesce(h.git, (select w.git from work_log w where w.project_id = v_id and w.git is not null order by w.at desc limit 1)),
    'locations', coalesce((select jsonb_agg(jsonb_build_object('kind', kind, 'value', value)) from project_locators where project_id = v_id), '[]'));
end $$;

-- The caller's projects, most recently worked on first.
create or replace function public.list_projects(p_limit int default 50) returns jsonb
language sql stable set search_path = public as $$
  select coalesce(jsonb_agg(x.j order by x.last_at desc nulls last), '[]') from (
    select jsonb_build_object(
             'id', e.id, 'name', e.name, 'aliases', e.aliases, 'pinned', e.pinned_at is not null,
             'status', (select c.value_enum from claims c where c.entity_id = e.id and c.predicate = 'status'
                         and c.status = 'active' and public.is_current(c) order by c.decided_at desc limit 1),
             'last_work_at', w.last_at, 'log_entries', coalesce(w.n, 0),
             'handoff_at', (select max(h.at) from handoffs h where h.project_id = e.id and h.undone_at is null),
             'open_count', (select count(*) from claims c where c.entity_id = e.id and c.predicate = 'open_question'
                             and c.status = 'active' and public.is_current(c)),
             'locations', coalesce((select jsonb_agg(jsonb_build_object('kind', l.kind, 'value', l.value))
                                      from project_locators l where l.project_id = e.id), '[]')) as j,
           greatest(w.last_at, e.updated_at) as last_at
      from entities e
      left join lateral (select max(at) as last_at, count(*) as n from work_log where project_id = e.id) w on true
     where e.owner_id = auth.uid() and e.kind = 'project' and e.merged_into is null
     order by greatest(w.last_at, e.updated_at) desc nulls last
     limit least(greatest(coalesce(p_limit, 50), 1), 200)) x
$$;

-- ===== 4. save-time enrichment ===============================================
-- array_to_string isn't immutable, so the generated column needs this wrapper.
create or replace function public.join_words(p text[]) returns text
language sql immutable as $$ select coalesce(array_to_string(p, ' '), '') $$;

alter table public.claims add column affects text[];
alter table public.claims add column affects_embedding extensions.vector(384);
alter table public.claims add column enriched_at timestamptz;
alter table public.claims drop column fts;
alter table public.claims add column fts tsvector generated always as (
  to_tsvector('simple', text || ' ' || coalesce(value_text, '') || ' ' || coalesce(value_enum, '') || ' ' || public.join_words(affects))
) stored;
create index claims_fts on public.claims using gin (fts);
create index claims_affects_embedding on public.claims using hnsw (affects_embedding extensions.vector_cosine_ops);
create index claims_unenriched on public.claims (owner_id, created_at desc)
  where enriched_at is null and status in ('active', 'pending') and op <> 'retract';

-- search_claims gets a fourth leg (the affects vector) and returns affects, so a hit like the
-- keyboard says why it matched.
drop function public.search_claims(text, text, uuid, int);
create function public.search_claims(
  p_query text, p_embedding text default null, p_project uuid default null, p_limit int default 10
) returns table (
  claim_id uuid, entity_id uuid, entity_name text, entity_kind text, predicate text, text text,
  value_entity_name text, confidence text, sensitivity text, valid_from date, valid_to date,
  quote text, source_id uuid, actor text, score float8, entity_line text, affects text[]
)
language sql stable set search_path = public, extensions as $$
  with
  q as (select public.any_word_tsquery(p_query) as tsq,
               ' ' || lower(regexp_replace(coalesce(p_query, ''), '[[:punct:]]', ' ', 'g')) || ' ' as padded),
  scope_entities as (
    select p_project as id where p_project is not null
    union
    select c.entity_id from claims c
     where p_project is not null and c.predicate = 'part_of' and c.value_entity_id = p_project and public.is_current(c)
  ),
  cur as (
    select c.* from claims c
     where c.owner_id = auth.uid() and public.is_current(c)
       and (p_project is null
            or c.entity_id in (select id from scope_entities)
            or c.value_entity_id in (select id from scope_entities)
            or exists (select 1 from claim_contexts x where x.claim_id = c.id and x.project_id in (select id from scope_entities)))
  ),
  fts as (
    select c.id, row_number() over (order by ts_rank(c.fts, q.tsq) desc) as rn
      from cur c, q where c.fts @@ q.tsq limit 50
  ),
  vec as (
    select c.id, row_number() over (order by c.embedding <=> p_embedding::vector) as rn
      from cur c where p_embedding is not null and c.embedding is not null
     order by c.embedding <=> p_embedding::vector limit 50
  ),
  aff as (                       -- what a memory could affect, matched by meaning
    select c.id, row_number() over (order by c.affects_embedding <=> p_embedding::vector) as rn
      from cur c where p_embedding is not null and c.affects_embedding is not null
     order by c.affects_embedding <=> p_embedding::vector limit 30
  ),
  named as (
    select e.id from entities e, q
     where e.owner_id = auth.uid() and e.merged_into is null and e.kind <> 'self'
       and (position(' ' || lower(e.name) || ' ' in q.padded) > 0
            or exists (select 1 from unnest(e.aliases) a where position(' ' || lower(a) || ' ' in q.padded) > 0))
  ),
  ent as (
    select c.id, row_number() over (order by c.created_at desc) as rn
      from cur c where c.entity_id in (select id from named) or c.value_entity_id in (select id from named)
     limit 50
  ),
  fused as (
    select id, sum(1.0 / (60 + rn)) as score
      from (select * from fts union all select * from vec union all select * from aff union all select * from ent) r
     group by id
  ),
  top_entities as (
    select c.entity_id as id from fused f join cur c on c.id = f.id
     group by c.entity_id order by max(f.score) desc limit 5
  ),
  hop as (
    select c.id, 0.002::float8 as score from cur c
     where c.value_entity_id in (select id from top_entities)
       and c.id not in (select id from fused)
  ),
  ranked as (
    select id, score from fused union all select id, score from hop
  )
  select c.id, c.entity_id, e.name, e.kind, c.predicate, c.text,
         ve.name, c.confidence, c.sensitivity, c.valid_from, c.valid_to,
         c.quote, c.source_id, c.actor, r.score, public.line_summary(c.entity_id), c.affects
    from ranked r
    join cur c on c.id = r.id
    join entities e on e.id = c.entity_id
    left join entities ve on ve.id = c.value_entity_id
   order by r.score desc, public.confidence_rank(c.confidence) desc, c.created_at desc
   limit least(greatest(coalesce(p_limit, 10), 1), 50)
$$;

-- ===== 5. what changed =======================================================
-- What started, stopped or changed in the window before p_before (a symptom's start, say). With
-- p_embedding (the symptom or question), rows are ranked by how close the memory or what it could
-- affect is to it; otherwise by kind of fact, then newest first. Import summaries rank last.
create or replace function public.what_changed(
  p_before date default null, p_days int default 365, p_embedding text default null,
  p_project uuid default null, p_limit int default 30
) returns jsonb
language sql stable set search_path = public, extensions as $$
  with
  w as (select coalesce(p_before, current_date) as hi,
               coalesce(p_before, current_date) - least(greatest(coalesce(p_days, 365), 1), 3650) as lo),
  rows as (
    select c.*,
           case when c.op = 'retract' then 'stopped'
                when c.valid_to is not null and c.valid_to between w.lo and w.hi then 'stopped'
                when c.op = 'supersede' then 'changed' else 'started' end as change,
           case when c.op = 'retract' or (c.valid_to is not null and c.valid_to between w.lo and w.hi)
                then coalesce(c.valid_to, c.decided_at::date) else coalesce(c.valid_from, c.decided_at::date) end as on_day,
           case when c.predicate in ('owns', 'uses', 'lives_in', 'works_at', 'role', 'pattern', 'decided', 'health_note',
                                     'relationship', 'works_on', 'status', 'constraint', 'goal') then 3
                when c.predicate in ('note', 'feels_about', 'prefers', 'rejects', 'trait', 'skill', 'money_note') then 2
                else 1 end
             - case when coalesce(c.client, '') like 'source-%' or coalesce(c.client, '') like 'import%' then 1 else 0 end as weight,
           case when p_embedding is null then null
                else 1 - least(coalesce(c.embedding <=> p_embedding::vector, 2),
                               coalesce(c.affects_embedding <=> p_embedding::vector, 2)) end as sim
      from claims c, w
     where c.owner_id = auth.uid() and c.decided_at is not null and c.status in ('active', 'superseded', 'retracted')
       and (p_project is null or c.entity_id = p_project
            or exists (select 1 from claim_contexts x where x.claim_id = c.id and x.project_id = p_project))
       and ((c.op <> 'retract' and coalesce(c.valid_from, c.decided_at::date) between w.lo and w.hi)
            or (c.valid_to is not null and c.valid_to between w.lo and w.hi and c.status <> 'retracted')
            or (c.op = 'retract' and c.decided_at::date between w.lo and w.hi))
  )
  select jsonb_build_object(
    'window', (select jsonb_build_object('from', lo, 'to', hi) from w),
    'changes', coalesce((select jsonb_agg(jsonb_build_object(
        'change', r.change, 'on', r.on_day, 'claim_id', r.id,
        'about', (select name from entities where id = r.entity_id), 'predicate', r.predicate,
        'text', r.text, 'affects', r.affects, 'confidence', r.confidence, 'sensitivity', r.sensitivity,
        'relevance', round(r.sim::numeric, 3)) order by r.ord)
      from (select x.*, row_number() over (
                     order by case when p_embedding is null then null else x.sim + 0.01 * x.weight end desc nulls last,
                              x.weight desc, x.on_day desc) as ord
              from rows x) r
     where r.ord <= least(greatest(coalesce(p_limit, 30), 1), 100)), '[]'))
$$;

-- ===== grants ================================================================
revoke execute on function public.project_for_write(text, text, text) from public, anon, authenticated;
revoke execute on function public.find_project(text, text, text) from public, anon;
revoke execute on function public.set_project_locators(uuid, text[], text[]) from public, anon;
revoke execute on function public.log_work(text, jsonb, text, text, jsonb, text, text) from public, anon;
revoke execute on function public.save_handoff(text, jsonb, text, text, jsonb, text, text) from public, anon;
revoke execute on function public.undo_handoff(uuid) from public, anon;
revoke execute on function public.delete_work_log(bigint[]) from public, anon;
revoke execute on function public.project_board(uuid, int) from public, anon;
revoke execute on function public.not_now_matches(uuid, text, text, int) from public, anon;
revoke execute on function public.resume_project(text, text, text, int) from public, anon;
revoke execute on function public.list_projects(int) from public, anon;
revoke execute on function public.search_claims(text, text, uuid, int) from public, anon;
revoke execute on function public.what_changed(date, int, text, uuid, int) from public, anon;
revoke execute on function public.caller_sees_project(uuid) from public, anon;

grant execute on function public.find_project(text, text, text) to authenticated;
grant execute on function public.set_project_locators(uuid, text[], text[]) to authenticated;
grant execute on function public.log_work(text, jsonb, text, text, jsonb, text, text) to authenticated;
grant execute on function public.save_handoff(text, jsonb, text, text, jsonb, text, text) to authenticated;
grant execute on function public.undo_handoff(uuid) to authenticated;
grant execute on function public.delete_work_log(bigint[]) to authenticated;
grant execute on function public.project_board(uuid, int) to authenticated;
grant execute on function public.not_now_matches(uuid, text, text, int) to authenticated;
grant execute on function public.resume_project(text, text, text, int) to authenticated;
grant execute on function public.list_projects(int) to authenticated;
grant execute on function public.search_claims(text, text, uuid, int) to authenticated;
grant execute on function public.what_changed(date, int, text, uuid, int) to authenticated;
grant execute on function public.caller_sees_project(uuid) to authenticated;
grant execute on function public.is_project_item(text) to authenticated;
grant execute on function public.normalize_repo(text) to authenticated;
grant execute on function public.normalize_folder(text) to authenticated;
grant execute on function public.loose_name(text) to authenticated;
grant execute on function public.join_words(text[]) to authenticated;
grant execute on function public.clean_git(jsonb) to authenticated;

-- ===== 6. Inbox cards know about project items ===============================
-- Each claim also carries the reason it was proposed with, the old item's status when it moves one
-- (replaces.predicate), and for project items, any Not now item it looks like (not_now), so the
-- Inbox can say "you cut this on Dec 1: nobody asked for it" before the user keeps it again.
create or replace function public.inbox_cards(p_limit int default 20)
returns jsonb
language sql stable set search_path = public, extensions as $$
  select coalesce(jsonb_agg(card order by (card->>'proposed_at') desc), '[]')
  from (
    select jsonb_build_object(
             'source_id', s.id, 'title', s.title, 'kind', s.kind, 'body', s.body,
             'sensitivity', s.sensitivity, 'confidence', s.confidence,
             'writer', public.actor_label(s.actor, s.client), 'actor', s.actor, 'client', s.client,
             'proposed_at', max(c.created_at),
             'claims', jsonb_agg(jsonb_build_object(
                 'id', c.id, 'op', c.op, 'predicate', c.predicate, 'text', c.text, 'quote', c.quote,
                 'entity', jsonb_build_object('id', e.id, 'name', e.name, 'kind', e.kind),
                 'value', coalesce(ve.name, c.value_text, c.value_enum, c.value_date::text,
                                   c.value_num::text || coalesce(' ' || c.value_unit, '')),
                 'confidence', c.confidence, 'sensitivity', c.sensitivity,
                 'valid_from', c.valid_from, 'valid_to', c.valid_to,
                 'reason', (select ev.reason from events ev where ev.claim_id = c.id and ev.op = 'propose' limit 1),
                 'project_item', public.is_project_item(c.predicate) and e.kind = 'project',
                 'replaces', case when t.id is null then null
                                  else jsonb_build_object('id', t.id, 'text', t.text, 'predicate', t.predicate) end,
                 'not_now', case when c.predicate in ('decided', 'hypothesis', 'open_question', 'next_step') and e.kind = 'project'
                                 then (select coalesce(jsonb_agg(jsonb_build_object('claim_id', m.claim_id, 'text', m.text,
                                                                  'reason', m.reason, 'since', m.since)), '[]')
                                         from public.not_now_matches(e.id, c.text, c.embedding::text, 2) m) end,
                 'projects', (select coalesce(jsonb_agg(pe.name), '[]') from claim_contexts x
                                join entities pe on pe.id = x.project_id where x.claim_id = c.id))
               order by c.created_at)) as card
      from claims c
      join sources s on s.id = c.source_id
      join entities e on e.id = c.entity_id
      left join entities ve on ve.id = c.value_entity_id
      left join claims t on t.id = c.target_id
     where c.owner_id = auth.uid() and c.status = 'pending'
     group by s.id
     order by max(c.created_at) desc
     limit least(greatest(coalesce(p_limit, 20), 1), 100)
  ) cards
$$;

-- ===== 7. item history shows status moves =====================================
-- Same as before plus each version's predicate (its status, for project items) and a writer label.
create or replace function public.claim_history(p_claim uuid) returns jsonb
language sql stable set search_path = public as $$
  with lin as (select lineage_id from claims where id = p_claim and owner_id = auth.uid())
  select jsonb_build_object(
    'versions', (select jsonb_agg(jsonb_build_object(
                   'id', c.id, 'op', c.op, 'status', c.status, 'predicate', c.predicate, 'text', c.text,
                   'valid_from', c.valid_from, 'valid_to', c.valid_to,
                   'actor', c.actor, 'client', c.client, 'writer', public.actor_label(c.actor, c.client), 'quote', c.quote,
                   'created_at', c.created_at, 'decided_at', c.decided_at) order by c.created_at)
                 from claims c where c.lineage_id = (select lineage_id from lin)),
    'events', (select jsonb_agg(jsonb_build_object(
                 'at', ev.at, 'op', ev.op, 'actor', ev.actor, 'client', ev.client,
                 'writer', public.actor_label(ev.actor, ev.client),
                 'claim_id', ev.claim_id, 'reason', ev.reason) order by ev.at)
               from events ev
              where ev.claim_id in (select id from claims where lineage_id = (select lineage_id from lin))))
$$;
