-- Search reused the grounding check's tokenizer, which drops every word shorter than 3
-- characters, so "AI", "UI", "UX" or "Go" never matched by keyword, and a query made only of
-- such words found nothing at all whenever the semantic leg was off (cold model start).
-- Search gets its own tokenizer: it keeps 2-letter words and drops only short filler words.
-- The grounding check (word_tokens / has_lexical_anchor) is unchanged.

create or replace function public.search_tokens(t text) returns text[]
language sql immutable as $$
  select coalesce(array_agg(distinct w), '{}')
  from regexp_split_to_table(lower(normalize(coalesce(t, ''), NFKC)),
         '[\s\.,;:!\?"''`\(\)\[\]\{\}<>/\\|\-–—…«»“”‘’*_#@~+=&%$^]+') as w
  where length(w) >= 2
    and w not in ('the','and','was','for','that','with','this','have','has','from','are','but',
                  'not','you','his','her','they','she','him','its','our','their','been','were',
                  'will','would','about','into','than','then','just','also','very',
                  -- short filler words that would otherwise match almost every claim
                  'is','to','of','in','on','at','an','it','me','my','we','do','be','so','or',
                  'as','by','if','am','he','us')
$$;

create or replace function public.any_word_tsquery(p_query text) returns tsquery
language sql immutable set search_path = public as $$
  select case when cardinality(t) = 0 then ''::tsquery
              else to_tsquery('simple', (select string_agg(format('%L', w), ' | ') from unnest(t) w)) end
    from (select public.search_tokens(p_query) as t) x
$$;

revoke execute on function public.search_tokens(text) from public, anon;
grant execute on function public.search_tokens(text) to authenticated;
