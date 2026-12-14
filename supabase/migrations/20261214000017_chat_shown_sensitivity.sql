-- What a chat read showed, by sensitivity, so a reply built on it is saved at least that private.
-- Claim ids alone miss text that comes back with no claim id: an entity's name and pinned summary,
-- and the status and goal facts that line_summary() prints into get_entity's "line", search's
-- "entity_line" and the project board's "line". Since the chat reads Private memories, those lines
-- can carry Private facts. SECURITY INVOKER: row-level security decides what counts, so a caller
-- only ever learns the sensitivity of rows it could read anyway.
create or replace function public.shown_sensitivities(p_claim_ids uuid[], p_entity_ids uuid[])
returns text[]
language sql stable security invoker set search_path = public as $$
  select coalesce(array_agg(distinct x.s order by x.s), '{}')
    from (
      select c.sensitivity as s from claims c where c.id = any (coalesce(p_claim_ids, '{}'))
      union all
      select e.sensitivity from entities e where e.id = any (coalesce(p_entity_ids, '{}'))
      union all
      -- the facts line_summary() can print for these entities (keep in step with it)
      select c.sensitivity from claims c
       where c.entity_id = any (coalesce(p_entity_ids, '{}'))
         and c.predicate in ('status', 'goal') and public.is_current(c)
    ) x
$$;

revoke execute on function public.shown_sensitivities(uuid[], uuid[]) from public, anon;
grant  execute on function public.shown_sensitivities(uuid[], uuid[]) to authenticated;
