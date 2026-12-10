-- Row Level Security.
-- Decision: RLS stays ON. Visitors (anon key) can READ everything, because the data is synthetic and the
-- brief asks for a public URL with no login. Nobody can WRITE with the anon key: saving a segment and
-- re-running resolution go through server code that uses the service role key, which never reaches the browser.
do $$
declare t text;
begin
  foreach t in array array['src_web_orders','src_quiz_signups','src_popup_tickets','contact','contact_source_link',
                           'interaction','consent_event','review_queue','merge_log','segment','resolution_run']
  loop
    execute format('alter table %I enable row level security', t);
    execute format('drop policy if exists "public read" on %I', t);
    execute format('create policy "public read" on %I for select to anon, authenticated using (true)', t);
  end loop;
end $$;

-- Views run with the caller's rights so the policies above apply to them too.
alter view v_src_rows    set (security_invoker = on);
alter view contact_360   set (security_invoker = on);
alter view data_quality  set (security_invoker = on);

-- Explicit grants (newer Supabase projects do not expose new tables to the API automatically).
grant usage on schema public to anon, authenticated, service_role;
grant select on all tables in schema public to anon, authenticated;
grant all on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role;
grant execute on all functions in schema public to anon, authenticated, service_role;
-- resolve_identities writes, so only the server may call it
revoke execute on function resolve_identities() from anon, authenticated, public;
