-- The only two writes the public site can make, as narrow database functions.
-- They run with the owner's rights (security definer), so the anon key needs no write access to any table
-- and no service role key has to live on the web server.

create or replace function save_segment(p_name text, p_description text, p_criteria jsonb)
returns bigint
language plpgsql security definer set search_path = public as $$
declare new_id bigint;
begin
  if coalesce(btrim(p_name), '') = '' then raise exception 'A segment needs a name'; end if;
  if jsonb_typeof(p_criteria) <> 'object' then raise exception 'criteria must be a JSON object'; end if;
  insert into segment(name, description, criteria)
  values (left(btrim(p_name), 80), nullif(left(btrim(coalesce(p_description, '')), 300), ''), p_criteria)
  returning segment_id into new_id;
  return new_id;
end $$;

-- Re-running resolution is safe to expose because it is idempotent: with no new source rows it creates nothing.
alter function resolve_identities() security definer set search_path = public;

revoke all on function save_segment(text, text, jsonb) from public;
grant execute on function save_segment(text, text, jsonb) to anon, authenticated, service_role;
grant execute on function resolve_identities() to anon, authenticated, service_role;
