-- Use a brand-neutral client label for the user's own Keep/Nope decisions,
-- so a product rename never needs a database change.

create or replace function public.review(p_claim_ids uuid[], p_decision text, p_reason text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_owner uuid := auth.uid();
  v_id uuid; v_out jsonb := '[]'::jsonb;
begin
  if v_owner is null then raise exception 'not authenticated'; end if;
  if public.caller_is_agent() then raise exception 'agents cannot review their own proposals'; end if;
  if p_decision not in ('keep','nope') then raise exception 'decision must be keep or nope'; end if;

  for v_id in
    select id from claims
     where id = any (p_claim_ids) and owner_id = v_owner and status = 'pending'
     order by created_at
  loop
    begin
      if p_decision = 'keep' then
        perform public.apply_claim(v_id, 'user', 'app', p_reason);
      else
        update claims set status = 'rejected', decided_at = now() where id = v_id;
        insert into events (owner_id, actor, client, op, claim_id, reason)
        values (v_owner, 'user', 'app', 'reject', v_id, p_reason);
      end if;
      v_out := v_out || jsonb_build_object('id', v_id, 'ok', true);
    exception when others then
      v_out := v_out || jsonb_build_object('id', v_id, 'ok', false, 'error', sqlerrm);
    end;
  end loop;
  return v_out;
end $$;
