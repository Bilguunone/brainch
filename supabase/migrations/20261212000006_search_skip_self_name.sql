-- The self entity is named "me" with aliases "I" and "myself", so almost every question
-- ("what did I decide...") matched it by name and pulled every self fact into the results.
-- Name matching now skips the self entity; its facts still surface through keywords and vectors.

create or replace function public.search_claims(
  p_query text, p_embedding text default null, p_project uuid default null, p_limit int default 10
) returns table (
  claim_id uuid, entity_id uuid, entity_name text, entity_kind text, predicate text, text text,
  value_entity_name text, confidence text, sensitivity text, valid_from date, valid_to date,
  quote text, source_id uuid, actor text, score float8, entity_line text
)
language sql stable set search_path = public, extensions as $$
  with
  q as (select public.any_word_tsquery(p_query) as tsq,
               ' ' || lower(regexp_replace(coalesce(p_query, ''), '[[:punct:]]', ' ', 'g')) || ' ' as padded),
  scope_entities as (            -- a project plus its part_of children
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
  named as (                     -- the query names an entity (exact name or alias, word-bounded)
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
      from (select * from fts union all select * from vec union all select * from ent) r
     group by id
  ),
  top_entities as (
    select c.entity_id as id from fused f join cur c on c.id = f.id
     group by c.entity_id order by max(f.score) desc limit 5
  ),
  hop as (                       -- 1-hop graph boost: facts linking to the top entities
    select c.id, 0.002::float8 as score from cur c
     where c.value_entity_id in (select id from top_entities)
       and c.id not in (select id from fused)
  ),
  ranked as (
    select id, score from fused union all select id, score from hop
  )
  select c.id, c.entity_id, e.name, e.kind, c.predicate, c.text,
         ve.name, c.confidence, c.sensitivity, c.valid_from, c.valid_to,
         c.quote, c.source_id, c.actor, r.score, public.line_summary(c.entity_id)
    from ranked r
    join cur c on c.id = r.id
    join entities e on e.id = c.entity_id
    left join entities ve on ve.id = c.value_entity_id
   order by r.score desc, public.confidence_rank(c.confidence) desc, c.created_at desc
   limit least(greatest(coalesce(p_limit, 10), 1), 50)
$$;
