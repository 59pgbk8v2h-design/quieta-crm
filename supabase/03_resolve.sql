-- Identity resolution. Five passes, strongest signal first. Idempotent: a source row that already has a
-- link is never reconsidered, so running this twice creates nothing new.
--
--  Pass 1  same normalised email                     -> same person          (score 1.00, automatic)
--  Pass 2  no usable email, same normalised phone    -> same person          (score 0.95, automatic)
--  Pass 3  same phone on two contacts, different email -> merge and FLAG     (score 0.80, automatic + review)
--  Pass 4  same name + same city, nothing else shared -> NOT merged, queued  (score 0.50, human review)
--  Pass 5  nothing matched                            -> its own contact     (score 0.00)
--  plus:   an exact duplicate row (same source id, export ran twice) is linked to the same contact.
--  plus:   one email, two different first names       -> kept as one contact, flagged (shared family address)

create or replace function live_contact(cid bigint) returns bigint
language sql stable as $$
  with recursive chain(id, nxt) as (
    select contact_id, merged_into from contact where contact_id = cid
    union all
    select c.contact_id, c.merged_into from contact c join chain on c.contact_id = chain.nxt
  )
  select id from chain where nxt is null limit 1
$$;

create or replace function resolve_identities() returns jsonb
language plpgsql as $$
declare
  r          record;
  cid        bigint;
  cand       bigint;
  winner     bigint;
  before     jsonb;
  after      jsonb;
  n_merges   int := 0;
begin
  select coalesce(jsonb_object_agg(match_method, n), '{}'::jsonb) into before
    from (select match_method, count(*) n from contact_source_link group by 1) t;

  -- ------------------------------------------------ exact duplicates: a later copy of an already-linked row
  for r in
    select s.* from v_src_rows s
    where not exists (select 1 from contact_source_link l
                      where l.source_name = s.source_name and l.source_row_id = s.raw_row_id)
      and exists (select 1 from v_src_rows o join contact_source_link l
                    on l.source_name = o.source_name and l.source_row_id = o.raw_row_id
                  where o.source_name = s.source_name and o.source_record_id = s.source_record_id
                    and o.raw_row_id < s.raw_row_id)
  loop
    select live_contact(l.contact_id) into cid
      from v_src_rows o join contact_source_link l on l.source_name = o.source_name and l.source_row_id = o.raw_row_id
     where o.source_name = r.source_name and o.source_record_id = r.source_record_id and o.raw_row_id < r.raw_row_id
     limit 1;
    insert into contact_source_link(contact_id, first_contact_id, source_name, source_row_id, match_method, match_score)
    values (cid, cid, r.source_name, r.raw_row_id, 'exact_duplicate', 1.00);
  end loop;

  -- ------------------------------------------------ pass 1: email
  for r in
    select s.* from v_src_rows s
    where s.email_norm is not null
      and not exists (select 1 from contact_source_link l
                      where l.source_name = s.source_name and l.source_row_id = s.raw_row_id)
    order by s.occurred_at nulls last, s.source_name, s.raw_row_id
  loop
    -- an exact duplicate of a row processed a moment ago in this same loop
    select live_contact(l.contact_id) into cid
      from v_src_rows o join contact_source_link l on l.source_name = o.source_name and l.source_row_id = o.raw_row_id
     where o.source_name = r.source_name and o.source_record_id = r.source_record_id limit 1;
    if cid is not null then
      insert into contact_source_link(contact_id, first_contact_id, source_name, source_row_id, match_method, match_score)
      values (cid, cid, r.source_name, r.raw_row_id, 'exact_duplicate', 1.00);
      continue;
    end if;

    select live_contact(contact_id) into cid from contact where email_norm = r.email_norm;
    if cid is null then
      insert into contact(email_norm, phone_norm, first_name, last_name, name_norm, city, created_by_rule)
      values (r.email_norm, r.phone_norm, display_first(r.raw_name), display_last(r.raw_name),
              r.name_norm, r.city, 'pass1_email')
      returning contact_id into cid;
    else
      -- shared family address: same email, a different first name -> flag, do not split automatically.
      -- Checked BEFORE filling any gap, so the second person's name never overwrites the first one's.
      if exists (select 1 from contact c where c.contact_id = cid
                   and c.name_norm is not null and r.name_norm is not null
                   and split_part(c.name_norm, ' ', 1) <> split_part(r.name_norm, ' ', 1)) then
        insert into review_queue(reason, source_name, source_row_id, contact_id, candidate_contact_id, detail)
        values ('shared_email_name_conflict', r.source_name, r.raw_row_id, cid, cid,
                'Email ' || r.email_norm || ' used by "' || r.raw_name || '"; contact is "' ||
                (select coalesce(first_name,'') from contact where contact_id = cid) || '"')
        on conflict do nothing;
      else
        -- same person: fill gaps only, never overwrite what an earlier source said
        update contact set phone_norm = coalesce(phone_norm, r.phone_norm),
                           city       = coalesce(city, r.city),
                           last_name  = coalesce(last_name, display_last(r.raw_name)),
                           name_norm  = case when name_norm is null or position(' ' in name_norm) = 0
                                             then coalesce(r.name_norm, name_norm) else name_norm end
         where contact_id = cid;
      end if;
    end if;
    insert into contact_source_link(contact_id, first_contact_id, source_name, source_row_id, match_method, match_score)
    values (cid, cid, r.source_name, r.raw_row_id, 'pass1_email', 1.00);
  end loop;

  -- ------------------------------------------------ pass 3: one phone on two live contacts with different emails
  -- (run right after pass 1 so that pass 2 attaches phone-only rows to the survivor)
  for r in
    select phone_norm, min(contact_id) as keep_id
      from contact where merged_into is null and phone_norm is not null
     group by phone_norm having count(*) > 1
  loop
    for cand in
      select contact_id from contact
       where merged_into is null and phone_norm = r.phone_norm and contact_id <> r.keep_id
    loop
      update contact set merged_into = r.keep_id where contact_id = cand;
      update contact_source_link set contact_id = r.keep_id, match_method = 'pass3_phone_merge', match_score = 0.80
       where contact_id = cand;
      insert into merge_log(loser_id, winner_id, rule, evidence)
      values (cand, r.keep_id, 'pass3_same_phone_different_email',
              'phone ' || r.phone_norm || ': ' || (select email_norm from contact where contact_id = cand) ||
              ' -> ' || (select email_norm from contact where contact_id = r.keep_id))
      on conflict do nothing;
      insert into review_queue(reason, contact_id, candidate_contact_id, detail, status)
      values ('merged_same_phone_different_email', cand, r.keep_id,
              'Merged automatically on phone ' || r.phone_norm || '. Check it is one person.', 'auto_merged')
      on conflict do nothing;
      n_merges := n_merges + 1;
    end loop;
  end loop;

  -- ------------------------------------------------ passes 2, 4, 5: rows with no usable email, in date order
  for r in
    select s.* from v_src_rows s
    where s.email_norm is null
      and not exists (select 1 from contact_source_link l
                      where l.source_name = s.source_name and l.source_row_id = s.raw_row_id)
    order by s.occurred_at nulls last, s.source_name, s.raw_row_id
  loop
    select live_contact(l.contact_id) into cid
      from v_src_rows o join contact_source_link l on l.source_name = o.source_name and l.source_row_id = o.raw_row_id
     where o.source_name = r.source_name and o.source_record_id = r.source_record_id limit 1;
    if cid is not null then
      insert into contact_source_link(contact_id, first_contact_id, source_name, source_row_id, match_method, match_score)
      values (cid, cid, r.source_name, r.raw_row_id, 'exact_duplicate', 1.00);
      continue;
    end if;

    cid := null;
    if r.phone_norm is not null then        -- pass 2
      select min(contact_id) into cid from contact where merged_into is null and phone_norm = r.phone_norm;
    end if;
    if cid is not null then
      update contact set name_norm = coalesce(name_norm, r.name_norm),
                         first_name = coalesce(first_name, display_first(r.raw_name)),
                         last_name  = coalesce(last_name, display_last(r.raw_name))
       where contact_id = cid;
      insert into contact_source_link(contact_id, first_contact_id, source_name, source_row_id, match_method, match_score)
      values (cid, cid, r.source_name, r.raw_row_id, 'pass2_phone', 0.95);
      continue;
    end if;

    -- pass 4 candidate: same full name and same city, nothing else in common
    cand := null;
    if r.name_norm is not null and position(' ' in r.name_norm) > 0 then
      select min(contact_id) into cand from contact
       where merged_into is null and name_norm = r.name_norm and city = r.city;
    end if;

    insert into contact(email_norm, phone_norm, first_name, last_name, name_norm, city, created_by_rule)
    values (null, r.phone_norm, display_first(r.raw_name), display_last(r.raw_name), r.name_norm, r.city,
            case when cand is null then 'pass5_new' else 'pass4_review' end)
    returning contact_id into cid;

    if cand is not null then
      insert into contact_source_link(contact_id, first_contact_id, source_name, source_row_id, match_method, match_score)
      values (cid, cid, r.source_name, r.raw_row_id, 'pass4_name_city_review', 0.50);
      insert into review_queue(reason, source_name, source_row_id, contact_id, candidate_contact_id, detail)
      values ('same_name_same_city', r.source_name, r.raw_row_id, cid, cand,
              '"' || r.raw_name || '" in ' || r.city || ' looks like contact ' || cand || '; different phone, no email.')
      on conflict do nothing;
    else
      insert into contact_source_link(contact_id, first_contact_id, source_name, source_row_id, match_method, match_score)
      values (cid, cid, r.source_name, r.raw_row_id, 'pass5_new', 0.00);
    end if;
  end loop;

  -- ------------------------------------------------ interactions and consent, from linked rows only
  insert into interaction(contact_id, occurred_at, type, product, amount_eur, channel, source_name, source_record_id)
  select l.contact_id, parse_source_ts(w.ordered_at), 'purchase', w.product, w.amount_eur, 'online', 'web_orders', w.order_id
    from src_web_orders w join contact_source_link l on l.source_name = 'web_orders' and l.source_row_id = w.raw_row_id
   where parse_source_ts(w.ordered_at) is not null
  on conflict (source_name, source_record_id) do nothing;

  insert into interaction(contact_id, occurred_at, type, product, amount_eur, channel, source_name, source_record_id)
  select l.contact_id, parse_source_ts(p.sold_at), 'purchase', p.product, p.amount_eur, 'popup', 'popup_tickets', p.ticket_id
    from src_popup_tickets p join contact_source_link l on l.source_name = 'popup_tickets' and l.source_row_id = p.raw_row_id
   where parse_source_ts(p.sold_at) is not null
  on conflict (source_name, source_record_id) do nothing;

  insert into interaction(contact_id, occurred_at, type, product, amount_eur, channel, source_name, source_record_id)
  select l.contact_id, parse_source_ts(q.signed_up_on), 'quiz_signup', q.quiz_result, null, 'web', 'quiz_signups', q.signup_id
    from src_quiz_signups q join contact_source_link l on l.source_name = 'quiz_signups' and l.source_row_id = q.raw_row_id
   where parse_source_ts(q.signed_up_on) is not null
  on conflict (source_name, source_record_id) do nothing;

  insert into consent_event(contact_id, channel, status, occurred_at, source_name, source_record_id)
  select l.contact_id, 'email', 'opt_in', parse_source_ts(q.signed_up_on), 'quiz_signups', q.signup_id
    from src_quiz_signups q join contact_source_link l on l.source_name = 'quiz_signups' and l.source_row_id = q.raw_row_id
   where q.newsletter_optin = 'yes'
  on conflict do nothing;
  insert into consent_event(contact_id, channel, status, occurred_at, source_name, source_record_id)
  select l.contact_id, 'email', 'opt_out', parse_source_ts(q.unsubscribed_on), 'quiz_signups', q.signup_id
    from src_quiz_signups q join contact_source_link l on l.source_name = 'quiz_signups' and l.source_row_id = q.raw_row_id
   where parse_source_ts(q.unsubscribed_on) is not null
  on conflict do nothing;
  insert into consent_event(contact_id, channel, status, occurred_at, source_name, source_record_id)
  select l.contact_id, 'email', 'opt_in', parse_source_ts(w.ordered_at), 'web_orders', w.order_id
    from src_web_orders w join contact_source_link l on l.source_name = 'web_orders' and l.source_row_id = w.raw_row_id
   where w.accepts_marketing = 'true'
  on conflict do nothing;
  insert into consent_event(contact_id, channel, status, occurred_at, source_name, source_record_id)
  select l.contact_id, 'sms', 'opt_in', parse_source_ts(w.ordered_at), 'web_orders', w.order_id
    from src_web_orders w join contact_source_link l on l.source_name = 'web_orders' and l.source_row_id = w.raw_row_id
   where w.sms_optin = 'true'
  on conflict do nothing;

  -- after a merge, history follows the survivor (the dead id still resolves through merged_into)
  update interaction  i set contact_id = live_contact(i.contact_id)
   where exists (select 1 from contact c where c.contact_id = i.contact_id and c.merged_into is not null);
  update consent_event e set contact_id = live_contact(e.contact_id)
   where exists (select 1 from contact c where c.contact_id = e.contact_id and c.merged_into is not null);

  select coalesce(jsonb_object_agg(match_method, n), '{}'::jsonb) into after
    from (select match_method, count(*) n from contact_source_link group by 1) t;

  insert into resolution_run(counts) values (jsonb_build_object(
    'links_by_method', after,
    'new_links_this_run', (select coalesce(sum((after->>k)::int - coalesce((before->>k)::int, 0)), 0)
                             from jsonb_object_keys(after) k),
    'merges_this_run', n_merges,
    'source_rows', (select count(*) from v_src_rows),
    'live_contacts', (select count(*) from contact where merged_into is null),
    'merged_contacts', (select count(*) from contact where merged_into is not null),
    'review_open', (select count(*) from review_queue where status = 'open')
  ));
  return (select counts from resolution_run order by run_id desc limit 1);
end $$;
