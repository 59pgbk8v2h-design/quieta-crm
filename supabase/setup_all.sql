-- ===== 01_schema.sql
-- QUIETA Cosmetics CRM · schema
-- Three kinds of table: raw sources (untouched), the person (contact), and what happens (interaction),
-- joined only through contact_source_link, which records which rule made each join.

-- ---------------------------------------------------------------- raw sources, exactly as exported
-- Every column is kept as text where the source system is not trustworthy (dates, emails, phones).
-- raw_row_id is a load surrogate: the source's own id is not unique because exports get duplicated.

create table if not exists src_web_orders (
  raw_row_id        bigint generated always as identity primary key,
  order_id          text,
  customer_name     text,
  email             text,
  phone             text,
  ordered_at        text,          -- 'yyyy-mm-dd HH:MM'
  product           text,
  qty               int,
  amount_eur        numeric(10,2),
  shipping_city     text,
  accepts_marketing text,          -- 'true' / 'false' checkbox at checkout
  sms_optin         text,
  loaded_at         timestamptz default now()
);

create table if not exists src_quiz_signups (
  raw_row_id        bigint generated always as identity primary key,
  signup_id         text,
  first_name        text,
  email             text,
  quiz_result       text,
  newsletter_optin  text,          -- 'yes' / 'no'
  signed_up_on      text,          -- 'yyyy-mm-dd'
  utm_source        text,
  unsubscribed_on   text,
  loaded_at         timestamptz default now()
);

create table if not exists src_popup_tickets (
  raw_row_id        bigint generated always as identity primary key,
  ticket_id         text,
  customer_name     text,
  mobile            text,
  sold_at           text,          -- 'dd/mm/yyyy'
  market            text,
  product           text,
  amount_eur        numeric(10,2),
  stamp_card        text,
  loaded_at         timestamptz default now()
);

-- ---------------------------------------------------------------- the person
-- contact_id is minted here, belongs to no source, never changes and is never reused.
-- Email and phone are attributes used to FIND a person, not the key.
create table if not exists contact (
  contact_id      bigint generated always as identity (start with 10001) primary key,
  email_norm      text unique,                 -- normalised; the typed value stays in the source
  phone_norm      text,                        -- +34XXXXXXXXX
  first_name      text,                        -- for display, as first seen
  last_name       text,
  name_norm       text,                        -- for comparison only
  city            text,
  merged_into     bigint references contact(contact_id),   -- a dead id points at its survivor
  created_by_rule text not null,
  created_at      timestamptz default now()
);
create index if not exists contact_phone_idx on contact(phone_norm);
create index if not exists contact_name_city_idx on contact(name_norm, city);

-- Which source row became which person, and why. No link row, no merge.
create table if not exists contact_source_link (
  link_id             bigint generated always as identity primary key,
  contact_id          bigint not null references contact(contact_id),  -- current owner (after merges)
  first_contact_id    bigint not null references contact(contact_id),  -- owner when first resolved
  source_name         text not null check (source_name in ('web_orders','quiz_signups','popup_tickets')),
  source_row_id       bigint not null,                                  -- raw_row_id in that source
  match_method        text not null,
  match_score         numeric(3,2) not null,
  resolved_at         timestamptz default now(),
  unique (source_name, source_row_id)          -- one source row resolves to at most one contact
);
create index if not exists link_contact_idx on contact_source_link(contact_id);

-- Everything that happened, many per person, each with a date.
create table if not exists interaction (
  interaction_id    bigint generated always as identity primary key,
  contact_id        bigint not null references contact(contact_id),
  occurred_at       timestamptz not null,
  type              text not null,            -- purchase | quiz_signup
  product           text,
  amount_eur        numeric(10,2),
  channel           text,                     -- online | popup | web
  source_name       text not null,
  source_record_id  text not null,            -- the source's own id (order_id, ticket_id, signup_id)
  unique (source_name, source_record_id)      -- an export that ran twice cannot double-count revenue
);
create index if not exists interaction_contact_idx on interaction(contact_id, occurred_at);

-- Consent is evidence, not a checkbox on the contact: every opt-in and opt-out, dated, with its source.
create table if not exists consent_event (
  consent_event_id  bigint generated always as identity primary key,
  contact_id        bigint not null references contact(contact_id),
  channel           text not null check (channel in ('email','sms')),
  status            text not null check (status in ('opt_in','opt_out')),
  occurred_at       timestamptz not null,
  source_name       text not null,
  source_record_id  text not null,
  unique (source_name, source_record_id, channel, status)
);
create index if not exists consent_contact_idx on consent_event(contact_id, channel, occurred_at);

-- Pass 4 and the flags: suspected matches a human must look at. Nothing here is merged automatically.
create table if not exists review_queue (
  review_id            bigint generated always as identity primary key,
  reason               text not null,
  source_name          text,
  source_row_id        bigint,
  contact_id           bigint references contact(contact_id),   -- the record under suspicion
  candidate_contact_id bigint references contact(contact_id),   -- who it might be
  detail               text,
  status               text not null default 'open',            -- open | auto_merged
  created_at           timestamptz default now(),
  unique (reason, contact_id, candidate_contact_id)
);

-- Every merge, so it can be explained and reversed.
create table if not exists merge_log (
  merge_id    bigint generated always as identity primary key,
  loser_id    bigint not null references contact(contact_id),
  winner_id   bigint not null references contact(contact_id),
  rule        text not null,
  evidence    text,
  merged_at   timestamptz default now(),
  unique (loser_id)
);

-- Saved segments store the definition, never the rows.
create table if not exists segment (
  segment_id   bigint generated always as identity primary key,
  name         text not null,
  description  text,
  criteria     jsonb not null,
  activation   text,
  created_at   timestamptz default now(),
  updated_at   timestamptz default now()
);

-- One row per run of the resolution routine, with its counts.
create table if not exists resolution_run (
  run_id   bigint generated always as identity primary key,
  ran_at   timestamptz default now(),
  counts   jsonb not null
);

-- ===== 02_normalise.sql
-- Normalisation: pure functions, applied on the way INTO the golden record, never written back to a source.
-- Every function returns NULL when the input is unusable instead of guessing.

-- Email: trim, lowercase, drop a +tag (ana+shop@x.com -> ana@x.com).
-- Decision: we do NOT remove dots in Gmail addresses. That rule is true for one provider only and
-- applying it everywhere would merge different people.
create or replace function norm_email(raw text) returns text
language sql immutable as $$
  select case
    when e ~ '^[a-z0-9._%-]+@[a-z0-9.-]+\.[a-z]{2,}$' then e
    else null end
  from (select regexp_replace(lower(btrim(coalesce(raw, ''))), '\+[^@]*@', '@') as e) s
$$;

-- Spanish mobile: keep digits, drop a 34 / 0034 prefix, require 9 digits starting with 6 or 7.
create or replace function norm_phone(raw text) returns text
language sql immutable as $$
  select case
    when d ~ '^[67][0-9]{8}$' then '+34' || d
    else null end
  from (
    select case
      when x ~ '^0034[0-9]{9}$' then substr(x, 5)
      when x ~ '^34[0-9]{9}$'   then substr(x, 3)
      else x end as d
    from (select regexp_replace(coalesce(raw, ''), '[^0-9]', '', 'g') as x) a
  ) b
$$;

-- Accents removed for comparison only (portable: no extension needed).
create or replace function strip_accents(raw text) returns text
language sql immutable as $$
  select translate(raw, 'áàäâãéèëêíìïîóòöôõúùüûñçÁÀÄÂÃÉÈËÊÍÌÏÎÓÒÖÔÕÚÙÜÛÑÇ',
                        'aaaaaeeeeiiiiooooouuuuncAAAAAEEEEIIIIOOOOOUUUUNC')
$$;

-- Name: for comparison only. A value containing digits is a phone typed in the wrong box -> NULL.
create or replace function norm_name(raw text) returns text
language sql immutable as $$
  select case
    when raw is null or raw ~ '[0-9]' or btrim(raw) = '' then null
    else lower(strip_accents(regexp_replace(btrim(raw), '\s+', ' ', 'g'))) end
$$;

-- Dates: the three formats our sources use. Anything else -> NULL.
create or replace function parse_source_ts(raw text) returns timestamptz
language plpgsql immutable as $$
begin
  if raw ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$' then
    return to_timestamp(raw, 'YYYY-MM-DD HH24:MI')::timestamp at time zone 'Europe/Madrid';   -- wall-clock Madrid time
  elsif raw ~ '^\d{4}-\d{2}-\d{2}$' then
    return (to_date(raw, 'YYYY-MM-DD') + time '12:00') at time zone 'Europe/Madrid';   -- noon: a date-only value never slips to another day
  elsif raw ~ '^\d{2}/\d{2}/\d{4}$' then
    return (to_date(raw, 'DD/MM/YYYY') + time '12:00') at time zone 'Europe/Madrid';
  end if;
  return null;
exception when others then
  return null;
end $$;

-- Name split for display: first word = first name, rest = last name.
create or replace function display_first(raw text) returns text
language sql immutable as $$
  select case when raw ~ '[0-9]' then null
              else initcap(split_part(regexp_replace(btrim(raw), '\s+', ' ', 'g'), ' ', 1)) end
$$;
create or replace function display_last(raw text) returns text
language sql immutable as $$
  select case when raw ~ '[0-9]' then null
              else nullif(initcap(substr(regexp_replace(btrim(raw), '\s+', ' ', 'g'),
                     length(split_part(regexp_replace(btrim(raw), '\s+', ' ', 'g'), ' ', 1)) + 2)), '') end
$$;

-- Normalised views over the raw sources: one row per raw row, nothing changed in the source.
create or replace view v_src_rows as
  select 'web_orders'::text as source_name, raw_row_id, order_id as source_record_id,
         customer_name as raw_name, norm_email(email) as email_norm, norm_phone(phone) as phone_norm,
         norm_name(customer_name) as name_norm, shipping_city as city,
         parse_source_ts(ordered_at) as occurred_at
    from src_web_orders
  union all
  select 'quiz_signups', raw_row_id, signup_id, first_name, norm_email(email), null, norm_name(first_name),
         null, parse_source_ts(signed_up_on)
    from src_quiz_signups
  union all
  select 'popup_tickets', raw_row_id, ticket_id, customer_name, null, norm_phone(mobile), norm_name(customer_name),
         'Madrid',   -- every stall is in Madrid; the till has no city field
         parse_source_ts(sold_at)
    from src_popup_tickets;

-- ===== 03_resolve.sql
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

-- ===== 04_views.sql
-- Derived attributes, lifecycle, consent, data quality and segments.
-- Nothing here is typed by hand: every value is computed from interaction and consent_event.

-- "Today" is a parameter so the numbers are reproducible: the synthetic data ends on 2026-12-10.
create or replace function crm_today() returns date language sql stable as $$ select date '2026-12-10' $$;

create or replace view contact_360 as
with p as (
  select contact_id,
         count(*) filter (where type = 'purchase')                                    as purchases,
         coalesce(sum(amount_eur) filter (where type = 'purchase'), 0)                as total_spend_eur,
         min(occurred_at) filter (where type = 'purchase')                            as first_purchase_at,
         max(occurred_at) filter (where type = 'purchase')                            as last_purchase_at,
         max(occurred_at) filter (where type = 'purchase'
                                    and product in ('Slow Body Oil 100 ml', 'Ritual Kit')) as last_body_oil_at,
         max(occurred_at)                                                             as last_interaction_at,
         min(occurred_at)                                                             as first_seen_at,
         count(*) filter (where type = 'purchase' and channel = 'online')             as online_purchases,
         count(*) filter (where type = 'purchase' and channel = 'popup')              as popup_purchases,
         (array_agg(product order by occurred_at desc) filter (where type = 'quiz_signup'))[1] as quiz_result,
         (array_agg(source_name order by occurred_at))[1]                              as acquisition_source,
         bool_or(product = 'Slow Body Oil 100 ml' or product = 'Ritual Kit')          as bought_body_oil,
         bool_or(product = 'Night Balm 50 ml')                                        as bought_night_balm,
         bool_or(product = 'Unplug Shower Oil 200 ml')                                as bought_shower_oil
    from interaction group by contact_id
),
consent as (
  select distinct on (contact_id, channel) contact_id, channel, status, occurred_at, source_name
    from consent_event
   order by contact_id, channel, occurred_at desc, (status = 'opt_out') desc
),
s as (
  select contact_id, array_agg(distinct source_name order by source_name) as sources, count(*) as source_rows
    from contact_source_link group by contact_id
)
select
  c.contact_id, c.first_name, c.last_name, c.email_norm, c.phone_norm, c.city, c.created_by_rule,
  coalesce(p.purchases, 0)                       as purchases,
  coalesce(p.total_spend_eur, 0)                 as total_spend_eur,
  p.first_purchase_at, p.last_purchase_at, p.last_body_oil_at, p.last_interaction_at, p.first_seen_at,
  coalesce(p.online_purchases, 0) as online_purchases, coalesce(p.popup_purchases, 0) as popup_purchases,
  p.quiz_result, p.acquisition_source,
  coalesce(p.bought_body_oil, false) as bought_body_oil,
  coalesce(p.bought_night_balm, false) as bought_night_balm,
  coalesce(p.bought_shower_oil, false) as bought_shower_oil,
  (crm_today() - p.last_purchase_at::date)       as days_since_last_purchase,
  (crm_today() - p.last_body_oil_at::date)       as days_since_body_oil,
  (p.last_body_oil_at::date + 60)                as next_refill_due,
  case
    when coalesce(p.purchases, 0) = 0                           then 'prospect'
    when crm_today() - p.last_purchase_at::date > 180           then 'lapsed'
    when p.purchases >= 2                                       then 'repeat'
    else 'customer'
  end                                            as lifecycle_stage,
  case when coalesce(p.purchases, 0) > 0
       then ntile(10) over (partition by (coalesce(p.purchases, 0) > 0) order by p.total_spend_eur) end
                                                 as value_decile,
  coalesce(ce.status = 'opt_in', false)          as consent_email,
  ce.occurred_at                                 as consent_email_at,
  ce.source_name                                 as consent_email_source,
  coalesce(cs.status = 'opt_in', false)          as consent_sms,
  (c.email_norm is not null and coalesce(ce.status = 'opt_in', false))   as reachable_email,
  (c.phone_norm is not null and coalesce(cs.status = 'opt_in', false))   as reachable_sms,
  coalesce(s.sources, '{}')                      as sources,
  coalesce(s.source_rows, 0)                     as source_rows
from contact c
left join p        on p.contact_id = c.contact_id
left join consent ce on ce.contact_id = c.contact_id and ce.channel = 'email'
left join consent cs on cs.contact_id = c.contact_id and cs.channel = 'sms'
left join s        on s.contact_id = c.contact_id
where c.merged_into is null;

-- ---------------------------------------------------------------- data quality panel: six numbers + denominators
create or replace view data_quality as
with live as (select * from contact_360),
t as (select count(*)::numeric as n from live),
rows_ as (select count(*)::numeric as n from v_src_rows)
select 'usable_email' as metric, 'Contacts with a usable email' as label,
       (select count(*) from live where email_norm is not null) as value, (select n from t) as denominator, 'contacts' as of_what, 1 as ord
union all
select 'consent_email', 'Contacts with email consent today',
       (select count(*) from live where reachable_email), (select n from t), 'contacts', 2
union all
select 'rows_collapsed', 'Source rows that resolved into an existing person',
       (select n from rows_) - (select count(*) from contact), (select n from rows_), 'source rows', 3
union all
select 'merges', 'Contacts merged after the fact (pass 3)',
       (select count(*) from contact where merged_into is not null), (select count(*) from contact), 'ids minted', 4
union all
select 'unresolved', 'Source rows that matched nobody (pass 4 + 5)',
       (select count(*) from contact_source_link where match_method in ('pass4_name_city_review','pass5_new')),
       (select n from rows_), 'source rows', 5
union all
select 'stale_24m', 'Contacts with no interaction in 24 months',
       (select count(*) from live where last_interaction_at < (crm_today() - interval '24 months')),
       (select n from t), 'contacts', 6
union all
select 'unreachable', 'Contacts reachable on no channel',
       (select count(*) from live where not reachable_email and not reachable_sms), (select n from t), 'contacts', 7;

-- ---------------------------------------------------------------- segments
-- A segment is a rule. criteria is JSON; every key is optional and they combine with AND.
-- The consent filter is NOT a criterion: it is applied here, at the bottom, always.
--   lifecycle:          ["prospect","customer","repeat","lapsed"]
--   min_spend / max_spend:                    euros
--   min_days_since_purchase / max_days_since_purchase
--   min_days_since_body_oil / max_days_since_body_oil
--   min_purchases / max_purchases
--   min_value_decile:   1..10
--   bought / not_bought: "body_oil" | "night_balm" | "shower_oil"
--   acquisition_source: "web_orders" | "quiz_signups" | "popup_tickets"
--   quiz_result:        "Unplug" | "Slow down" | "Seal" | "Scent"
--   only_popup:         true  (bought only at a stall)
-- Rule only, WITHOUT the consent floor. Used only to show how many people consent removes;
-- never exported, never an audience.
create or replace function segment_members_unfiltered(criteria jsonb)
returns setof contact_360
language sql stable as $$
  select * from contact_360 c
  where (criteria->'lifecycle' is null or jsonb_array_length(criteria->'lifecycle') = 0
         or c.lifecycle_stage in (select jsonb_array_elements_text(criteria->'lifecycle')))
    and (criteria->>'min_spend' is null or c.total_spend_eur >= (criteria->>'min_spend')::numeric)
    and (criteria->>'max_spend' is null or c.total_spend_eur <= (criteria->>'max_spend')::numeric)
    and (criteria->>'min_purchases' is null or c.purchases >= (criteria->>'min_purchases')::int)
    and (criteria->>'max_purchases' is null or c.purchases <= (criteria->>'max_purchases')::int)
    and (criteria->>'min_days_since_purchase' is null or c.days_since_last_purchase >= (criteria->>'min_days_since_purchase')::int)
    and (criteria->>'max_days_since_purchase' is null or c.days_since_last_purchase <= (criteria->>'max_days_since_purchase')::int)
    and (criteria->>'min_days_since_body_oil' is null or c.days_since_body_oil >= (criteria->>'min_days_since_body_oil')::int)
    and (criteria->>'max_days_since_body_oil' is null or c.days_since_body_oil <= (criteria->>'max_days_since_body_oil')::int)
    and (criteria->>'min_value_decile' is null or c.value_decile >= (criteria->>'min_value_decile')::int)
    and (criteria->>'bought' is null
         or (criteria->>'bought' = 'body_oil' and c.bought_body_oil)
         or (criteria->>'bought' = 'night_balm' and c.bought_night_balm)
         or (criteria->>'bought' = 'shower_oil' and c.bought_shower_oil))
    and (criteria->>'not_bought' is null
         or (criteria->>'not_bought' = 'body_oil' and not c.bought_body_oil)
         or (criteria->>'not_bought' = 'night_balm' and not c.bought_night_balm)
         or (criteria->>'not_bought' = 'shower_oil' and not c.bought_shower_oil))
    and (criteria->>'acquisition_source' is null or c.acquisition_source = criteria->>'acquisition_source')
    and (criteria->>'quiz_result' is null or c.quiz_result = criteria->>'quiz_result')
    and (coalesce((criteria->>'only_popup')::boolean, false) = false
         or (c.popup_purchases > 0 and c.online_purchases = 0))
$$;

-- The audience. Same rule, plus the consent floor at the bottom: email audiences only contain people with a
-- usable email AND a live opt-in. This is not a criterion and the interface cannot switch it off.
create or replace function segment_members(criteria jsonb)
returns setof contact_360
language sql stable as $$
  select * from segment_members_unfiltered(criteria) c
   where c.email_norm is not null
     and c.consent_email = true
$$;

create or replace function segment_count(criteria jsonb) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'audience', (select count(*) from segment_members(criteria)),
    'matching_before_consent', (select count(*) from segment_members_unfiltered(criteria))
  )
$$;

-- The export: only what a campaign needs. No phone, no spend, no address.
create or replace function segment_export(criteria jsonb)
returns table(contact_id bigint, first_name text, email text, quiz_result text, next_refill_due date)
language sql stable as $$
  select contact_id, first_name, email_norm, quiz_result, next_refill_due
    from segment_members(criteria) order by contact_id
$$;

-- ===== 05_security.sql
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

-- ===== 06_seed.sql
-- Generated by scripts/build_seed.py from /data. Raw rows, exactly as exported.
-- Loads only if the source tables are empty, so running it twice does nothing.

insert into src_web_orders (order_id, customer_name, email, phone, ordered_at, product, qty, amount_eur, shipping_city, accepts_marketing, sms_optin)
select * from (values
  ('W-10580', 'Elena Martín', '', '0034608290229', '2026-08-07 16:09', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-11156', 'Mario Pérez', 'mario.perez6@example.net', '612-469-315', '2024-12-23 17:26', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10141', 'carmen rodríguez', 'CARMEN.RODRIGUEZ@EXAMPLE.COM', '727 849 818', '2025-08-06 12:33', 'Slow Body Oil 100 ml', 1, 34.00, 'Barcelona', 'false', 'false'),
  ('W-10552', 'Marcos Martínez', 'marcos.martinez@example.org', '', '2026-01-06 11:09', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Getafe', 'true', 'false'),
  ('W-11183', 'Ruben Jimenez', ' ruben.jimenez@mail.example', '639597965', '2026-10-09 10:32', 'Ritual Kit', 1, 69.00, 'Bilbao', 'false', 'false'),
  ('W-10206', 'Óscar Núñez', 'Oscar.nunez@example.net', '683-123-076', '2025-07-03 14:48', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10904', 'ELENA RAMOS', 'elena.ramos@example.org', '711 919 507', '2025-06-05 14:26', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10025', 'ANDREA DÍAZ', '', '744 798 030', '2026-12-04 09:02', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'false'),
  ('W-10991', 'Laura Santos', ' laura.santos@correo.example', '736754454', '2026-06-13 22:55', 'Ritual Kit', 1, 69.00, 'Barcelona', 'false', 'false'),
  ('W-10453', 'noelia rodríguez', 'noelia.rodriguez@correo.example', '640-117-033', '2026-02-25 20:16', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'true', 'false'),
  ('W-11005', 'LUCÍA MORENO', 'lucia.moreno43@example.org', '', '2024-09-02 13:34', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-11149', 'Miriam Vázquez', 'Miriam.vazquez@mail.example', '+34 760 83 19 07', '2025-07-22 20:18', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'true'),
  ('W-10606', 'Ainhoa Alonso', 'AINHOA.ALONSO@CORREO.EXAMPLE', '+34 754 49 34 58', '2026-04-20 22:32', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Sevilla', 'true', 'false'),
  ('W-10698', 'Adrián  Ruiz', 'ADRIAN.RUIZ@EXAMPLE.COM', '617-144-068', '2026-04-09 22:36', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10164', 'Alvaro Vazquez', 'alvaro.vazquez@example.net', '733 183 463', '2026-10-03 17:34', 'Off-Switch Mist 50 ml', 1, 16.00, 'Getafe', 'true', 'true'),
  ('W-11000', 'cristina díaz', ' cristina.diaz@example.com', '', '2026-06-04 17:02', 'Night Balm 50 ml', 1, 28.00, 'Pozuelo de Alarcón', 'false', 'false'),
  ('W-10809', 'Carmen Martínez', 'carmen.martinez62@example.net', '0034744883078', '2026-03-09 14:53', 'Night Balm 50 ml', 2, 56.00, 'Madrid', 'false', 'false'),
  ('W-10406', 'Rocio Ruiz', '', '701 018 773', '2026-07-07 23:04', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'true'),
  ('W-10625', 'Adrián Rubio', 'ADRIAN.RUBIO@EXAMPLE.COM', '603 089 709', '2026-07-29 19:54', 'Slow Body Oil 100 ml', 1, 34.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-10115', 'Inés Martínez', ' ines.martinez@mail.example', '0034730464274', '2026-03-01 19:48', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Alcalá de Henares', 'false', 'false'),
  ('W-10071', 'TOMÁS DÍAZ', 'tomas.diaz@example.net', '674-045-207', '2026-05-28 08:42', 'Night Balm 50 ml', 1, 28.00, 'Málaga', 'false', 'false'),
  ('W-10378', 'Alba Medina', 'alba.medina@example.net', '757478642', '2026-11-18 22:58', 'Night Balm 50 ml', 1, 28.00, 'Valencia', 'false', 'true'),
  ('W-10293', 'RAQUEL CRUZ', '', '0034651966117', '2026-01-08 19:57', 'Night Balm 50 ml', 1, 28.00, 'Barcelona', 'true', 'false'),
  ('W-10911', 'Nerea Rubio', 'NEREA.RUBIO77@CORREO.EXAMPLE', '609-055-462', '2024-11-08 08:45', 'Off-Switch Mist 50 ml', 1, 16.00, 'Valladolid', 'false', 'false'),
  ('W-11191', 'Rubén Jiménez', 'ruben.jimenez@mail.example', '639597965', '2026-11-05 09:50', 'Slow Body Oil 100 ml', 1, 34.00, 'Bilbao', 'false', 'false'),
  ('W-10478', 'Inés Gutiérrez', 'Ines.gutierrez@mail.example', '700 928 503', '2025-04-03 09:03', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10887', 'maría vázquez', 'maria.vazquez@example.org', '0034643852900', '2026-10-11 15:02', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'true'),
  ('W-10032', 'INÉS MÉNDEZ', 'ines.mendez99@mail.example', '766-470-215', '2026-01-04 20:04', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Valencia', 'false', 'true'),
  ('W-10786', 'paula hernández', 'Paula.hernandez88+shop@mail.example', '670303182', '2025-10-04 23:40', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Valladolid', 'false', 'false'),
  ('W-10922', 'María Marín', 'Maria.marin@example.org', '638 424 295', '2025-12-21 20:52', 'Slow Body Oil 100 ml', 1, 34.00, 'Getafe', 'true', 'false'),
  ('W-11146', 'Pablo  Marín', 'PABLO.MARIN@CORREO.EXAMPLE', '0034712960942', '2026-10-24 16:21', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-11190', 'Rubén  Jiménez', 'Ruben.jimenez@mail.example', '639597965', '2026-10-28 14:49', 'Off-Switch Mist 50 ml', 1, 16.00, 'Bilbao', 'false', 'false'),
  ('W-10388', 'JULIA IGLESIAS', 'julia.iglesias@example.org ', '+34 748 41 11 76', '2026-03-08 12:00', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Valencia', 'true', 'false'),
  ('W-11107', 'Ainhoa  Álvarez', 'AINHOA.ALVAREZ46@CORREO.EXAMPLE', '616 604 197', '2024-11-27 09:27', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'false'),
  ('W-10132', 'javier ramírez', 'javier.ramirez12@mail.example', '+34 781 68 93 80', '2026-08-15 14:11', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'true', 'true'),
  ('W-11215', 'Sergio Cortés', 'sergio.cortes@example.net', '+34 637 53 23 88', '2026-07-16 15:49', 'Ritual Kit', 1, 69.00, 'Pozuelo de Alarcón', 'false', 'true'),
  ('W-10036', 'Inés Méndez', 'Ines.mendez99@mail.example', '766-470-215', '2026-08-23 17:41', 'Night Balm 50 ml', 2, 56.00, 'Valencia', 'false', 'false'),
  ('W-11093', 'Óscar Moreno', 'oscar.moreno@example.net', '+34 673 52 10 51', '2025-09-24 10:03', 'Ritual Kit', 1, 69.00, 'Valencia', 'true', 'false'),
  ('W-10439', 'DANIEL MORENO', 'daniel.moreno4949.work@correo.example', '732 359 770', '2026-11-09 12:49', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'true'),
  ('W-10560', 'MARCOS MARTÍNEZ', 'MARCOS.MARTINEZ@EXAMPLE.ORG', '', '2026-08-20 11:06', 'Night Balm 50 ml', 1, 28.00, 'Getafe', 'true', 'false'),
  ('W-11116', 'Natalia Gil', 'natalia.gil@example.com', '661 389 334', '2025-07-29 13:06', 'Night Balm 50 ml', 1, 28.00, 'Alcalá de Henares', 'true', 'false'),
  ('W-10568', 'Sergio Martín', 'SERGIO.MARTIN@EXAMPLE.NET', '+34 748 77 87 98', '2025-08-12 13:05', 'Ritual Kit', 2, 138.00, 'Valencia', 'true', 'false'),
  ('W-10470', 'óscar fernández', 'oscar.fernandez@example.com', '639 172 690', '2026-06-20 10:11', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10215', 'Oscar Nunez', 'oscar.nunez@example.net', '683-123-076', '2026-09-09 13:52', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'true'),
  ('W-10198', 'Óscar Sanz', 'OSCAR.SANZ@MAIL.EXAMPLE', '627 004 073', '2026-08-07 11:51', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Valladolid', 'true', 'false'),
  ('W-10720', 'Adrian Sanz', 'adrian.sanz@example.com', '', '2025-11-19 11:36', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10536', 'Sofía Iglesias', 'sofia.iglesias@mail.example', '779 429 312', '2024-12-31 09:22', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'true'),
  ('W-11221', 'Raquel Méndez', 'raquel.mendez86@mail.example', '+34 768 51 25 00', '2026-01-02 11:06', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-10212', 'Óscar Núñez', ' oscar.nunez at example.net', '683-123-076', '2025-12-14 22:05', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10889', 'Javier Castro', ' javier.castro@mail.example', '+34 774 22 72 40', '2026-11-24 15:45', 'Slow Body Oil 100 ml', 1, 34.00, 'Zaragoza', 'true', 'false'),
  ('W-10762', 'RAQUEL SUÁREZ', 'raquel.suarez@example.org', '', '2026-10-21 23:30', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10317', 'Victoria González', 'victoria.gonzalez@example.com', '722778482', '2025-12-30 13:35', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10839', 'íñigo hernández', 'inigo.hernandez45@mail.example', '', '2026-01-31 19:00', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10649', 'Sara Prieto', 'sara.prieto@correo.example ', '0034781562699', '2026-11-22 13:31', 'Ritual Kit', 1, 69.00, 'Alcalá de Henares', 'true', 'false'),
  ('W-10424', 'Rubén Domínguez', 'ruben.dominguez@example.org ', '', '2026-09-03 22:30', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Barcelona', 'true', 'false'),
  ('W-10713', 'Beatriz Gómez', ' beatriz.gomez27@mail.example', '713 323 615', '2026-01-06 17:16', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Zaragoza', 'true', 'true'),
  ('W-10750', 'Elena Iglesias', 'elena.iglesias@example.org', '+34 792 39 74 04', '2026-10-31 14:00', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-11167', 'Nerea Domínguez', 'nerea.dominguez@mail.example', '', '2026-02-10 11:17', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10268', 'NEREA GUTIÉRREZ', 'NEREA.GUTIERREZ@MAIL.EXAMPLE', '', '2026-11-13 13:35', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10844', 'Hugo Delgado', 'Hugo.delgado@correo.example', '755-700-315', '2024-09-17 18:21', 'Slow Body Oil 100 ml', 1, 34.00, 'Málaga', 'false', 'true'),
  ('W-10937', 'Nerea Romero', 'NEREA.ROMERO@EXAMPLE.NET', '665-828-367', '2026-11-03 20:04', 'Ritual Kit', 2, 138.00, 'Barcelona', 'false', 'true'),
  ('W-10775', 'Pablo Navarro', 'pablo.navarro@example.net', '', '2026-07-20 17:20', 'Ritual Kit', 1, 69.00, 'Valencia', 'true', 'false'),
  ('W-10843', 'Hugo Vázquez', 'hugo.vazquez@example.org', '678385160', '2026-01-30 20:19', 'Slow Body Oil 100 ml', 1, 34.00, 'Getafe', 'true', 'false'),
  ('W-10427', 'DANIEL MORENO', 'daniel.moreno19@example.org', '732 359 770', '2024-09-22 11:47', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10188', 'PATRICIA DOMÍNGUEZ', 'PATRICIA.DOMINGUEZ94@CORREO.EXAMPLE', '780-492-133', '2025-12-09 09:39', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'true'),
  ('W-11026', 'ANDRÉS MARÍN', 'Andres.marin@example.org', '0034679692361', '2025-07-31 09:40', 'Slow Body Oil 100 ml', 2, 68.00, 'Madrid', 'true', 'false'),
  ('W-11104', 'Ainhoa Álvarez', 'AINHOA.ALVAREZ46@CORREO.EXAMPLE', '616 604 197', '2024-10-21 22:44', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10295', 'maría torres', 'maria.torres@mail.example', '713-746-269', '2025-05-28 13:32', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10550', 'Ainhoa Marín', 'ainhoa.marin@example.com', '', '2026-08-30 09:33', 'Ritual Kit', 1, 69.00, 'Alcalá de Henares', 'false', 'false'),
  ('W-10521', 'Laura Guerrero', 'laura.guerrero68@mail.example', '+34 759 89 48 17', '2026-05-01 16:38', 'Ritual Kit', 2, 138.00, 'Madrid', 'false', 'false'),
  ('W-10220', 'Miriam López', 'miriam.lopez@example.org', '+34 787 59 11 15', '2026-01-04 13:54', 'Night Balm 50 ml', 1, 28.00, 'Valencia', 'false', 'false'),
  ('W-10089', 'Marta Ruiz', 'marta.ruiz42@mail.example', '0034669207936', '2026-01-16 12:33', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Pozuelo de Alarcón', 'true', 'true'),
  ('W-10952', 'Pablo Jiménez', 'pablo.jimenez@example.com ', '', '2026-04-04 17:45', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10848', 'Hugo Delgado', 'hugo.delgado2660.work@example.org', '755-700-315', '2025-06-30 13:17', 'Ritual Kit', 1, 69.00, 'Málaga', 'false', 'true'),
  ('W-10376', 'Silvia Ramírez', ' silvia.ramirez82@example.org', '699-796-248', '2025-09-30 23:00', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10969', 'Miriam Ortiz', 'miriam.ortiz@correo.example', '623 953 327', '2026-10-28 10:45', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'true'),
  ('W-11170', 'Beatriz Diaz', 'BEATRIZ.DIAZ69@MAIL.EXAMPLE', '', '2026-05-25 21:39', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Madrid', 'true', 'false'),
  ('W-11080', 'Pablo Muñoz', 'pablo.munoz@example.com', '652-059-696', '2026-08-12 13:29', 'Slow Body Oil 100 ml', 1, 34.00, 'Alcalá de Henares', 'true', 'false'),
  ('W-10608', 'Ainhoa  Alonso', 'ainhoa.alonso@correo.example ', '+34 754 49 34 58', '2026-10-12 22:53', 'Off-Switch Mist 50 ml', 1, 16.00, 'Sevilla', 'true', 'true'),
  ('W-10342', 'Ainhoa Pérez', ' ainhoa.perez+shop@correo.example', '785 768 540', '2026-02-17 20:43', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10758', 'RAQUEL SUÁREZ', 'RAQUEL.SUAREZ@EXAMPLE.ORG', '', '2026-03-11 16:10', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10083', 'Marcos Ramírez', 'Marcos.ramirez@example.com', '766-614-177', '2025-03-25 14:21', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Madrid', 'false', 'true'),
  ('W-11040', 'Raquel Moreno', 'raquel.moreno@correo.example', '', '2026-04-26 16:44', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10340', 'Ainhoa  Pérez', 'ainhoa.perez@correo.example', '785 768 540', '2025-03-27 09:39', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10312', 'andrés garcía', 'andres.garcia@example.net', '', '2026-06-24 11:40', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10421', 'RUBÉN DOMÍNGUEZ', 'ruben.dominguez@example.org', '', '2026-06-19 09:21', 'Slow Body Oil 100 ml', 1, 34.00, 'Barcelona', 'true', 'false'),
  ('W-10039', 'Laura  Gutiérrez', 'Laura.gutierrez@example.org', '669 251 902', '2025-11-02 22:59', 'Slow Body Oil 100 ml', 1, 34.00, 'Sevilla', 'false', 'false'),
  ('W-11143', 'Pablo Marín', 'Pablo.marin@correo.example', '0034712960942', '2026-01-08 15:01', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10303', 'íñigo alonso', 'Inigo.alonso@mail.example', '', '2025-05-24 18:50', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10897', 'Sara Navarro', 'SARA.NAVARRO5@EXAMPLE.NET', '615-738-403', '2026-10-29 15:11', 'Off-Switch Mist 50 ml', 1, 16.00, 'Barcelona', 'true', 'true'),
  ('W-10988', 'Laura Santos', 'laura.santos@correo.example', '736754454', '2026-03-04 09:33', 'Slow Body Oil 100 ml', 2, 68.00, 'Barcelona', 'false', 'true'),
  ('W-11172', 'Alba Moreno', 'alba.moreno@example.com', '661-297-050', '2026-05-30 09:59', 'Slow Body Oil 100 ml', 2, 68.00, 'Madrid', 'true', 'false'),
  ('W-10505', 'Carmen Ortega', 'Carmen.ortega@mail.example', '0034635253546', '2024-11-20 10:07', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Sevilla', 'true', 'true'),
  ('W-10957', 'RUBÉN SANTOS', '', '+34 600 19 93 36', '2025-11-23 22:21', 'Slow Body Oil 100 ml', 1, 34.00, 'Bilbao', 'true', 'true'),
  ('W-11019', 'Cristina Sánchez', 'cristina.sanchez@correo.example', '0034676492480', '2025-07-22 12:58', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10813', 'RAQUEL RODRÍGUEZ', 'RAQUEL.RODRIGUEZ@EXAMPLE.COM', '734 874 134', '2025-06-26 18:19', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'false'),
  ('W-10798', 'Mario Fernández', 'MARIO.FERNANDEZ@MAIL.EXAMPLE', '', '2026-11-02 15:04', 'Ritual Kit', 1, 69.00, 'Zaragoza', 'true', 'false'),
  ('W-10347', 'Nerea Prieto', 'nerea.prieto@example.net', '0034772501258', '2026-07-04 15:14', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10709', 'Iván  Domínguez', 'Ivan.dominguez@example.org', '0034766953916', '2026-12-03 15:47', 'Off-Switch Mist 50 ml', 1, 16.00, 'Valencia', 'false', 'false'),
  ('W-10152', 'Álvaro Vázquez', 'alvaro.vazquez@example.net', '733 183 463', '2025-01-12 10:05', 'Night Balm 50 ml', 2, 56.00, 'Getafe', 'true', 'false'),
  ('W-10224', 'MIRIAM LÓPEZ', 'miriam.lopez@example.org', '+34 787 59 11 15', '2026-11-26 23:03', 'Slow Body Oil 100 ml', 1, 34.00, 'Valencia', 'false', 'false'),
  ('W-10614', 'Miriam Cortés', 'miriam.cortes@example.com', '628-260-494', '2026-09-26 14:53', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10686', 'andrés rubio', 'andres.rubio@example.org', '0034666133055', '2026-02-13 12:57', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10080', 'Natalia Vázquez', 'natalia.vazquez@example.org', '677 601 019', '2024-12-12 20:53', 'Slow Body Oil 100 ml', 1, 34.00, 'Getafe', 'true', 'false'),
  ('W-10302', 'MARÍA TORRES', 'maria.torres@mail.example', '713-746-269', '2026-01-23 18:41', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'true'),
  ('W-10314', 'ANDRÉS GARCÍA', 'ANDRES.GARCIA@EXAMPLE.NET', '', '2026-09-09 22:30', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10794', 'Mario Fernández', 'Mario.fernandez@mail.example', '', '2025-12-12 09:52', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Zaragoza', 'true', 'false'),
  ('W-10484', 'Noelia Suarez', 'Noelia.suarez@correo.example', '+34 722 24 32 67', '2025-12-08 14:21', 'Night Balm 50 ml', 1, 28.00, 'Alcalá de Henares', 'false', 'true'),
  ('W-11037', 'Raquel Moreno', 'RAQUEL.MORENO@CORREO.EXAMPLE', '', '2026-03-06 16:17', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-10404', 'DANIEL SERRANO', ' daniel.serrano@correo.example', '', '2026-12-03 16:23', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-11118', 'Marta Gomez', 'marta.gomez@example.net', '0034761227862', '2026-06-25 20:56', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Málaga', 'true', 'false'),
  ('W-10702', 'Iván Domínguez', '', '0034766953916', '2026-04-18 22:30', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Valencia', 'false', 'false'),
  ('W-10011', 'Beatriz Prieto', 'BEATRIZ.PRIETO83@EXAMPLE.ORG', '+34 700 29 75 79', '2026-03-05 14:53', 'Ritual Kit', 1, 69.00, 'Barcelona', 'true', 'false'),
  ('W-10108', 'Andrea  Ortiz', '', '634-447-120', '2026-11-19 11:47', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10973', 'Irene Cano', 'irene.cano@example.org ', '', '2025-03-29 13:42', 'Slow Body Oil 100 ml', 2, 68.00, 'Getafe', 'true', 'false'),
  ('W-10257', 'Laura González', 'Laura.gonzalez@example.com', '720171211', '2026-05-08 14:40', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Valladolid', 'false', 'false'),
  ('W-10043', 'Ruben Cruz', 'ruben.cruz54@example.com', '665386280', '2026-07-31 16:50', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10031', 'Inés Méndez', 'INES.MENDEZ99@MAIL.EXAMPLE', '766-470-215', '2025-08-17 18:53', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Valencia', 'false', 'true'),
  ('W-10368', 'Laura Cortés', 'LAURA.CORTES@EXAMPLE.NET', '', '2025-01-03 13:45', 'Off-Switch Mist 50 ml', 2, 32.00, 'Madrid', 'false', 'false'),
  ('W-10586', 'Julia Martínez', 'julia.martinez@example.com', '+34 649 34 10 23', '2025-12-19 12:47', 'Slow Body Oil 100 ml', 2, 68.00, 'Madrid', 'false', 'false'),
  ('W-10659', 'elena guerrero', 'elena.guerrero@example.org', '715 384 020', '2025-07-27 17:07', 'Slow Body Oil 100 ml', 2, 68.00, 'Madrid', 'false', 'true'),
  ('W-10769', 'pablo navarro', 'PABLO.NAVARRO@EXAMPLE.NET', '', '2025-12-12 18:14', 'Night Balm 50 ml', 1, 28.00, 'Valencia', 'true', 'false'),
  ('W-10893', 'Inés  Hernández', 'INES.HERNANDEZ@MAIL.EXAMPLE', '+34 705 10 51 01', '2026-11-24 22:14', 'Slow Body Oil 100 ml', 1, 34.00, 'Zaragoza', 'false', 'false'),
  ('W-10817', 'Raquel Rodríguez', 'Raquel.rodriguez@example.com', '734 874 134', '2025-12-14 13:25', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10482', 'Inés Gutiérrez', 'ines.gutierrez@mail.example', '700 928 503', '2026-03-13 08:07', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10178', 'Lucía López', 'LUCIA.LOPEZ2@EXAMPLE.ORG', '703935302', '2025-12-05 21:45', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10974', 'cristina ruiz', 'Cristina.ruiz@mail.example', '', '2024-09-04 19:36', 'Ritual Kit', 1, 69.00, 'Sevilla', 'true', 'false'),
  ('W-10926', 'ALBA RAMÍREZ', '', '0034768432883', '2025-10-01 17:39', 'Ritual Kit', 1, 69.00, 'Getafe', 'true', 'false'),
  ('W-10174', 'Beatriz Pérez', 'BEATRIZ.PEREZ58@MAIL.EXAMPLE', '+34 635 93 09 52', '2025-09-30 17:12', 'Off-Switch Mist 50 ml', 2, 32.00, 'Madrid', 'false', 'false'),
  ('W-10624', 'Raquel Ortega', 'Raquel.ortega@correo.example', '+34 760 87 56 55', '2025-08-05 23:57', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'true'),
  ('W-10290', 'Cristina Molina', 'Cristina.molina@correo.example', '0034656026908', '2025-05-14 12:43', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'false'),
  ('W-10066', 'Tomás Díaz', 'tomas.diaz@example.net', '674-045-207', '2025-07-14 12:37', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Málaga', 'false', 'false'),
  ('W-10223', 'Miriam López', 'Miriam.lopez@example.org', '+34 787 59 11 15', '2026-07-05 09:04', 'Slow Body Oil 100 ml', 1, 34.00, 'Valencia', 'false', 'false'),
  ('W-10286', 'Cristina Molina', 'cristina.molina@correo.example', '0034656026908', '2025-04-26 23:45', 'Off-Switch Mist 50 ml', 2, 32.00, 'Madrid', 'false', 'false'),
  ('W-10195', 'Mario Cruz', 'mario.cruz14@example.com', '', '2025-12-01 12:36', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-11089', 'Ainhoa Lozano', 'AINHOA.LOZANO43@CORREO.EXAMPLE', '+34 678 11 28 38', '2024-10-31 22:13', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'true'),
  ('W-10265', 'Óscar Suárez', 'oscar.suarez18@example.org', '690774443', '2025-09-07 19:19', 'Ritual Kit', 2, 138.00, 'Zaragoza', 'true', 'false'),
  ('W-10351', 'Natalia  Cruz', 'Natalia.cruz82@example.com', '', '2025-08-14 16:40', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10238', 'Álvaro García', 'Alvaro.garcia@example.net', '0034732183552', '2026-10-09 10:47', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'false', 'false'),
  ('W-10282', 'Jorge Cruz', 'jorge.cruz@example.net', '602-463-414', '2026-03-27 22:40', 'Off-Switch Mist 50 ml', 2, 32.00, 'Madrid', 'false', 'false'),
  ('W-10254', 'LAURA GONZÁLEZ', 'Laura.gonzalez@example.com', '720171211', '2025-02-10 14:26', 'Night Balm 50 ml', 1, 28.00, 'Valladolid', 'false', 'true'),
  ('W-11048', 'Paula Muñoz', 'paula.munoz83@example.com', '+34 692 40 02 45', '2025-11-25 16:26', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Getafe', 'false', 'false'),
  ('W-10339', 'Ainhoa Pérez', 'Ainhoa.perez@correo.example', '785 768 540', '2025-01-02 17:23', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-11020', 'Cristina Sánchez', 'Cristina.sanchez@correo.example', '0034676492480', '2025-12-08 12:11', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'true'),
  ('W-10143', 'CARMEN RODRÍGUEZ', 'carmen.rodriguez@example.com', '727 849 818', '2026-02-17 13:43', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Barcelona', 'false', 'true'),
  ('W-10248', 'Laura Gonzalez', '', '720171211', '2024-09-20 23:05', 'Night Balm 50 ml', 1, 28.00, 'Valladolid', 'false', 'false'),
  ('W-10266', 'ÓSCAR SUÁREZ', 'oscar.suarez18@example.org', '690774443', '2026-01-27 14:44', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Zaragoza', 'true', 'false'),
  ('W-10631', 'Rubén Suárez', 'ruben.suarez@example.net', '765-476-585', '2025-05-09 08:23', 'Ritual Kit', 1, 69.00, 'Málaga', 'false', 'true'),
  ('W-10331', 'Hugo Iglesias', 'hugo.iglesias@mail.example', '651 839 463', '2025-05-22 18:27', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10985', 'Andrés  Santos', 'andres.santos27@example.com', '', '2025-03-04 18:47', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10670', 'Jorge Santos', 'jorge.santos@example.net', '', '2026-12-02 18:59', 'Slow Body Oil 100 ml', 1, 34.00, 'Zaragoza', 'true', 'false'),
  ('W-11023', 'Andrés Marín', ' andres.marin@example.org', '0034679692361', '2024-10-12 15:35', 'Ritual Kit', 2, 138.00, 'Madrid', 'true', 'false'),
  ('W-10855', 'Claudia Dominguez', 'claudia.dominguez@example.net', '', '2026-08-23 20:48', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-11117', 'NATALIA GIL', 'natalia.gil@example.com', '661 389 334', '2026-08-09 12:55', 'Night Balm 50 ml', 1, 28.00, 'Alcalá de Henares', 'true', 'false'),
  ('W-10329', 'Javier Álvarez', 'javier.alvarez88@example.com', '0034621279497', '2026-04-01 14:08', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Málaga', 'true', 'false'),
  ('W-10474', 'Óscar Fernández', 'Oscar.fernandez@example.com', '639 172 690', '2026-06-21 23:10', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10668', 'Rocío Jiménez', 'rocio.jimenez@mail.example', '', '2026-11-27 17:20', 'Slow Body Oil 100 ml', 2, 68.00, 'Madrid', 'true', 'false'),
  ('W-10577', 'Elena Martín', 'elena.martin@correo.example ', '0034608290229', '2025-10-01 14:42', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-11103', 'Raquel Santos', 'RAQUEL.SANTOS16@CORREO.EXAMPLE', '', '2024-12-30 20:24', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10822', 'Nerea Martín', 'NEREA.MARTIN@MAIL.EXAMPLE', '', '2026-05-23 23:20', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Valladolid', 'true', 'false'),
  ('W-10764', 'Raquel Suárez', ' raquel.suarez@example.org', '', '2026-12-04 23:48', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10645', 'Ines Alonso', 'Ines.alonso@mail.example', '', '2026-05-28 12:57', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10963', 'Paula Sanchez', 'paula.sanchez@example.com', '', '2026-10-30 20:54', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Madrid', 'false', 'false'),
  ('W-10467', 'Andrés Vázquez', 'Andres.vazquez98@example.net', '649678453', '2026-09-27 12:31', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'false', 'true'),
  ('W-10640', 'Ainhoa Iglesias', 'Ainhoa.iglesias24@correo.example', '0034795984566', '2026-02-14 12:18', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10464', 'Andrés Vázquez', 'andres.vazquez98@example.net ', '649678453', '2025-10-07 11:28', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'true'),
  ('W-11123', 'IVÁN CASTILLO', 'IVAN.CASTILLO92@MAIL.EXAMPLE', '610-074-400', '2026-07-20 13:37', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10960', 'PAULA SÁNCHEZ', 'paula.sanchez@example.com', '', '2026-09-18 10:28', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10396', 'Gonzalo Vázquez', 'Gonzalo.vazquez@example.net', '', '2025-04-16 08:36', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Valencia', 'true', 'false'),
  ('W-10572', 'Elena Martín', 'elena.martin@correo.example', '0034608290229', '2024-11-01 21:41', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10390', 'marta méndez', 'marta.mendez@example.org', '', '2025-12-28 21:13', 'Night Balm 50 ml', 1, 28.00, 'Alcalá de Henares', 'false', 'false'),
  ('W-11163', 'Nerea Domínguez', ' nerea.dominguez@mail.example', '', '2025-07-03 10:13', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10603', 'AINHOA ALONSO', 'ainhoa.alonso@correo.example', '+34 754 49 34 58', '2026-03-06 21:02', 'Ritual Kit', 1, 69.00, 'Sevilla', 'true', 'false'),
  ('W-11140', 'Pablo Marin', 'pablo.marin@correo.example ', '0034712960942', '2025-12-09 19:15', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Madrid', 'true', 'false'),
  ('W-10233', 'óscar muñoz', 'oscar.munoz@example.com', '648 755 895', '2026-06-17 10:50', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10517', 'LAURA GUERRERO', 'LAURA.GUERRERO68@MAIL.EXAMPLE', '+34 759 89 48 17', '2026-01-28 22:19', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'true'),
  ('W-10494', 'Íñigo Serrano', 'inigo.serrano@example.org', '0034655319450', '2026-08-19 17:18', 'Off-Switch Mist 50 ml', 1, 16.00, 'Valladolid', 'false', 'true'),
  ('W-10834', 'Blanca Gutiérrez', ' blanca.gutierrez@correo.example', '', '2026-09-19 13:44', 'Slow Body Oil 100 ml', 1, 34.00, 'Pozuelo de Alarcón', 'false', 'false'),
  ('W-10745', 'Elena Iglesias', 'elena.iglesias@example.org ', '+34 792 39 74 04', '2025-08-23 09:21', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10845', 'Hugo Delgado', 'hugo.delgado@correo.example ', '755-700-315', '2025-06-23 21:35', 'Ritual Kit', 2, 138.00, 'Málaga', 'false', 'false'),
  ('W-10564', 'Sergio Martín', 'sergio.martin@example.net', '+34 748 77 87 98', '2024-11-29 09:26', 'Slow Body Oil 100 ml', 1, 34.00, 'Valencia', 'true', 'true'),
  ('W-10243', 'Cristina Lozano', '', '+34 754 77 40 98', '2025-07-03 14:55', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-11012', 'Lucía Moreno', 'lucia.moreno43@example.org', '', '2026-03-19 08:12', 'Slow Body Oil 100 ml', 2, 68.00, 'Madrid', 'false', 'false'),
  ('W-10042', 'Rubén  Cruz', ' ruben.cruz54@example.com', '665386280', '2025-08-30 09:18', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10355', 'Natalia Cruz', ' natalia.cruz82@example.com', '', '2026-09-10 19:52', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10836', 'TOMÁS ORTIZ', '', '774-574-115', '2026-03-07 22:40', 'Slow Body Oil 100 ml', 1, 34.00, 'Sevilla', 'true', 'false'),
  ('W-10489', 'íñigo serrano', 'inigo.serrano@example.org', '0034655319450', '2025-09-07 13:48', 'Ritual Kit', 1, 69.00, 'Valladolid', 'false', 'false'),
  ('W-10872', 'Elena  Castillo', 'elena.castillo@example.com', '', '2025-03-27 18:48', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10675', 'Lucía  Suárez', 'LUCIA.SUAREZ@CORREO.EXAMPLE', '', '2026-02-19 11:13', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-11032', 'Andres Marin', 'andres.marin@example.org ', '0034679692361', '2026-08-09 13:59', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'true'),
  ('W-10537', 'Sofía  Iglesias', 'sofia.iglesias@mail.example', '779 429 312', '2026-03-12 20:05', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'true'),
  ('W-10513', 'Laura Guerrero', 'LAURA.GUERRERO68@MAIL.EXAMPLE', '+34 759 89 48 17', '2025-06-06 16:03', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Madrid', 'false', 'false'),
  ('W-11014', 'Lucia Moreno', 'lucia.moreno43@example.org', '', '2026-08-01 09:21', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-11171', 'Marta  Sánchez', 'marta.sanchez7408.work@example.org ', '+34 638 20 09 72', '2025-05-22 10:35', 'Ritual Kit', 2, 138.00, 'Madrid', 'false', 'false'),
  ('W-10760', 'Raquel Suárez', 'RAQUEL.SUAREZ@EXAMPLE.ORG', '', '2026-07-19 15:05', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-11061', 'Javier Santos', 'Javier.santos5091.work@correo.example', '0034648374399', '2025-05-26 09:01', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10415', 'Natalia Serrano', 'natalia.serrano@example.org', '', '2025-06-07 18:04', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10772', 'PABLO NAVARRO', 'pablo.navarro@example.net ', '', '2025-12-25 08:01', 'Off-Switch Mist 50 ml', 1, 16.00, 'Valencia', 'true', 'false'),
  ('W-10246', 'Cristina Lozano', 'CRISTINA.LOZANO@EXAMPLE.ORG', '+34 754 77 40 98', '2026-11-28 15:58', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'true'),
  ('W-10067', 'Tomás Díaz', 'tomas.diaz@example.net', '674-045-207', '2026-03-23 23:21', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Málaga', 'false', 'false'),
  ('W-11073', 'GONZALO DÍAZ', 'gonzalo.diaz@example.net', '693-292-069', '2026-08-23 21:06', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-11067', 'Gonzalo Díaz', 'Gonzalo.diaz@example.net', '693-292-069', '2025-02-18 17:00', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-11151', 'Miriam Vázquez', 'miriam.vazquez@mail.example', '+34 760 83 19 07', '2025-11-20 08:53', 'Slow Body Oil 100 ml', 2, 68.00, 'Madrid', 'false', 'false'),
  ('W-10452', 'Noelia Rodríguez', 'NOELIA.RODRIGUEZ@CORREO.EXAMPLE', '640-117-033', '2025-10-15 17:44', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10972', 'Irene Cano', 'irene.cano@example.org', '', '2024-11-27 20:43', 'Off-Switch Mist 50 ml', 1, 16.00, 'Getafe', 'true', 'false'),
  ('W-11198', 'Sara Gil', 'sara.gil@mail.example', '', '2025-10-10 21:03', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10362', 'Carmen  Núñez', 'carmen.nunez55@correo.example', '658949397', '2026-03-08 14:59', 'Night Balm 50 ml', 1, 28.00, 'Pozuelo de Alarcón', 'true', 'true'),
  ('W-10097', 'Raquel Romero', 'raquel.romero@example.com', '606 858 943', '2026-07-08 16:40', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10131', 'Sergio Cortés', 'sergio.cortes9936.work@correo.example ', '+34 637 53 23 88', '2026-08-25 15:49', 'Ritual Kit', 1, 69.00, 'Pozuelo de Alarcón', 'false', 'true'),
  ('W-10629', 'Maria Moreno', 'maria.moreno@example.org', '', '2026-04-21 12:51', 'Slow Body Oil 100 ml', 1, 34.00, 'Valencia', 'true', 'false'),
  ('W-10778', 'PABLO NAVARRO', 'pablo.navarro@example.net', '', '2026-08-04 11:03', 'Ritual Kit', 1, 69.00, 'Valencia', 'true', 'false'),
  ('W-10532', 'Sofía Iglesias', 'sofia.iglesias@mail.example', '779 429 312', '2024-10-26 12:55', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'true'),
  ('W-10691', 'Andrés Rubio', 'andres.rubio@example.org', '0034666133055', '2026-03-20 16:14', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10476', 'Natalia Navarro', 'natalia.navarro82@correo.example', '797 843 789', '2024-09-15 12:19', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10917', 'NEREA RUBIO', ' nerea.rubio77@correo.example', '609-055-462', '2026-12-09 10:13', 'Slow Body Oil 100 ml', 2, 68.00, 'Valladolid', 'false', 'false'),
  ('W-10502', 'Adrián Gil', 'Adrian.gil@example.org', '+34 797 48 83 53', '2025-07-14 21:47', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-11090', 'Ainhoa Lozano', 'ainhoa.lozano43@correo.example', '+34 678 11 28 38', '2024-11-07 18:05', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'true', 'true'),
  ('W-10236', 'álvaro garcía', ' alvaro.garcia@example.net', '0034732183552', '2024-09-17 11:17', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'false', 'false'),
  ('W-10574', 'Elena Martín', '', '0034608290229', '2025-09-26 12:55', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10320', 'Victoria González', 'victoria.gonzalez@example.com', '722778482', '2026-01-05 09:11', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'false'),
  ('W-10812', 'Blanca Rodríguez', 'Blanca.rodriguez38@example.org', '605-772-085', '2025-04-13 09:55', 'Ritual Kit', 1, 69.00, 'Málaga', 'false', 'false'),
  ('W-10121', 'Nerea Cortés', 'nerea.cortes51@example.net', '0034748924538', '2026-06-12 14:58', 'Night Balm 50 ml', 1, 28.00, 'Valencia', 'false', 'true'),
  ('W-11127', 'Íñigo Pérez', 'Inigo.perez@example.org', '+34 700 36 76 07', '2026-08-03 13:37', 'Ritual Kit', 2, 138.00, 'Madrid', 'false', 'false'),
  ('W-10146', 'Carmen Rodríguez', 'CARMEN.RODRIGUEZ@EXAMPLE.COM', '727 849 818', '2026-05-25 15:41', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Barcelona', 'false', 'false'),
  ('W-10075', 'TOMÁS DÍAZ', 'tomas.diaz+shop@example.net', '674-045-207', '2026-09-02 09:23', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Málaga', 'false', 'true'),
  ('W-10929', 'Irene Sanz', 'irene.sanz4926.work@example.org', '734635425', '2025-10-20 16:01', 'Slow Body Oil 100 ml', 1, 34.00, 'Málaga', 'true', 'false'),
  ('W-10158', 'Alvaro Vazquez', 'Alvaro.vazquez@example.net', '733 183 463', '2026-04-25 10:52', 'Off-Switch Mist 50 ml', 1, 16.00, 'Getafe', 'true', 'false'),
  ('W-11205', 'Natalia Santos', 'natalia.santos@example.net', '794 754 485', '2026-01-17 10:35', 'Night Balm 50 ml', 1, 28.00, 'Zaragoza', 'true', 'false'),
  ('W-10731', 'julia gonzález', 'julia.gonzalez90@example.com ', '0034622101636', '2026-10-13 20:26', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-11184', 'Ruben Jimenez', 'Ruben.jimenez@mail.example', '639597965', '2026-10-14 18:52', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Bilbao', 'false', 'false'),
  ('W-10049', 'Mario  Cortés', 'mario.cortes@mail.example', '0034734973551', '2025-01-11 13:17', 'Night Balm 50 ml', 1, 28.00, 'Bilbao', 'true', 'false'),
  ('W-10329', 'Javier Álvarez', 'javier.alvarez88@example.com', '0034621279497', '2026-04-01 14:08', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Málaga', 'true', 'false'),
  ('W-10134', 'Javier Ramírez', 'javier.ramirez12@mail.example ', '+34 781 68 93 80', '2026-08-21 13:06', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'true'),
  ('W-10894', 'Sara Navarro', 'SARA.NAVARRO5@EXAMPLE.NET', '615-738-403', '2026-05-18 23:07', 'Night Balm 50 ml', 1, 28.00, 'Barcelona', 'true', 'false'),
  ('W-10199', 'Óscar Núñez', 'oscar.nunez@example.net', '683-123-076', '2024-09-09 10:52', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10434', 'DANIEL MORENO', 'daniel.moreno19@example.org', '732 359 770', '2024-11-29 14:24', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'false'),
  ('W-10900', 'Sara Navarro', 'Sara.navarro5@example.net', '615-738-403', '2026-11-02 12:29', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Barcelona', 'true', 'false'),
  ('W-10244', 'Cristina Lozano', 'cristina.lozano@example.org', '+34 754 77 40 98', '2026-06-18 14:50', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'true'),
  ('W-10240', 'Hugo Blanco', 'hugo.blanco37@example.net', '', '2026-05-11 17:01', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-10526', 'Mario  Díaz', 'mario.diaz@example.org', '', '2025-01-01 08:26', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10111', 'Inés Martínez', 'ines.martinez@mail.example', '0034730464274', '2025-05-03 12:53', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Alcalá de Henares', 'false', 'true'),
  ('W-10977', 'Cristina Ruiz', 'cristina.ruiz@mail.example ', '', '2026-06-22 15:25', 'Night Balm 50 ml', 1, 28.00, 'Sevilla', 'true', 'false'),
  ('W-10087', 'Marta Ruiz', 'marta.ruiz42@mail.example', '0034669207936', '2025-07-27 22:34', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-10612', 'Miriam Cortés', ' miriam.cortes@example.com', '628-260-494', '2025-11-25 17:14', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'true'),
  ('W-10540', 'Maria Serrano', 'maria.serrano67@correo.example', '749736323', '2025-04-08 13:28', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'true'),
  ('W-11201', 'Sara Gil', 'Sara.gil@mail.example', '', '2026-10-06 16:14', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-10119', 'Elena Muñoz', 'elena.munoz4852.work@mail.example', '708 300 085', '2026-08-06 10:33', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-10018', 'Andrea Díaz', 'Andrea.diaz@mail.example', '744 798 030', '2025-05-19 22:51', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'true'),
  ('W-10291', 'Cristina Molina', 'cristina.molina@correo.example', '0034656026908', '2025-07-06 13:22', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'true'),
  ('W-10203', 'ÓSCAR NÚÑEZ', 'oscar.nunez@example.net', '683-123-076', '2025-05-02 13:06', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10734', 'NOELIA GARCÍA', 'noelia.garcia@example.net', '0034683754013', '2026-07-07 21:49', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'true'),
  ('W-10493', 'ÍÑIGO SERRANO', '', '0034655319450', '2026-01-30 20:05', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Valladolid', 'false', 'false'),
  ('W-10372', 'Silvia Ramírez', 'SILVIA.RAMIREZ82@EXAMPLE.ORG', '699-796-248', '2025-09-18 20:34', 'Night Balm 50 ml', 2, 56.00, 'Madrid', 'true', 'false'),
  ('W-10879', 'Elena Castillo', 'elena.castillo@example.com', '', '2026-06-02 13:30', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'true', 'false'),
  ('W-10228', 'MARCOS GUTIÉRREZ', 'marcos.gutierrez@mail.example ', '649435080', '2026-05-15 15:01', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10524', 'MARIO DÍAZ', 'mario.diaz@example.org', '', '2024-09-03 10:56', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10448', 'NOELIA RODRÍGUEZ', 'noelia.rodriguez@correo.example', '640-117-033', '2025-08-25 23:34', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10716', 'adrián sanz', 'adrian.sanz@example.com ', '', '2025-05-07 10:57', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-11175', 'Andrea Iglesias', 'andrea.iglesias3248.work@correo.example', '628-330-983', '2025-11-28 16:20', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10920', 'Mario Cano', 'MARIO.CANO@CORREO.EXAMPLE', '+34 665 00 64 48', '2025-11-15 21:45', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10736', 'Noelia García', 'noelia.garcia@example.net', '0034683754013', '2026-09-16 17:36', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10551', 'AINHOA MARÍN', 'ainhoa.marin@example.com', '', '2026-10-31 15:15', 'Slow Body Oil 100 ml', 1, 34.00, 'Alcalá de Henares', 'false', 'false'),
  ('W-10853', 'Hugo Delgado', 'hugo.delgado2660.work@example.org', '755-700-315', '2026-01-20 15:19', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Málaga', 'false', 'true'),
  ('W-10425', 'María Navarro', 'maria.navarro@example.net ', '', '2025-01-12 11:32', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-11110', 'Marcos Marín', ' marcos.marin@correo.example', '684 660 103', '2026-08-01 12:48', 'Slow Body Oil 100 ml', 1, 34.00, 'Zaragoza', 'false', 'true'),
  ('W-10052', 'Mario Cortés', 'mario.cortes@mail.example', '0034734973551', '2025-07-26 08:09', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Bilbao', 'true', 'false'),
  ('W-10655', 'ELENA GUERRERO', 'elena.guerrero@example.org', '715 384 020', '2025-07-21 13:16', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10101', 'Raquel Romero', 'raquel.romero@example.com', '606 858 943', '2026-08-02 12:21', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Madrid', 'false', 'false'),
  ('W-10334', 'HUGO IGLESIAS', 'HUGO.IGLESIAS5421.WORK@MAIL.EXAMPLE', '651 839 463', '2026-02-25 20:36', 'Slow Body Oil 100 ml', 2, 68.00, 'Madrid', 'true', 'true'),
  ('W-10902', 'Elena Ramos', 'elena.ramos@example.org', '711 919 507', '2025-02-17 19:41', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-11035', 'Andres Marin', 'andres.marin@example.org', '0034679692361', '2026-08-13 23:17', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'true'),
  ('W-10275', 'Jorge Cruz', 'jorge.cruz@example.net', '602-463-414', '2025-03-08 20:22', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'false', 'false'),
  ('W-10061', 'Mario Jimenez', ' mario.jimenez@correo.example', '788 028 873', '2026-06-21 11:48', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'true'),
  ('W-10683', 'Javier Gutiérrez', 'javier.gutierrez90@example.org', '', '2026-01-19 20:55', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-11130', 'Íñigo Pérez', 'inigo.perez9203.work@example.org', '+34 700 36 76 07', '2026-08-08 23:25', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10725', 'PABLO GUTIÉRREZ', 'Pablo.gutierrez@example.net', '0034680194350', '2026-06-10 09:12', 'Night Balm 50 ml', 2, 56.00, 'Madrid', 'true', 'false'),
  ('W-10007', 'Beatriz Prieto', 'beatriz.prieto83@example.org ', '+34 700 29 75 79', '2025-07-11 14:43', 'Slow Body Oil 100 ml', 1, 34.00, 'Barcelona', 'true', 'false'),
  ('W-11212', 'SARA RAMÍREZ', 'sara.ramirez@example.net', '', '2026-08-06 10:10', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'false'),
  ('W-10547', 'Ainhoa Marín', 'ainhoa.marin@example.com', '', '2025-12-11 12:38', 'Slow Body Oil 100 ml', 1, 34.00, 'Alcalá de Henares', 'false', 'false'),
  ('W-10326', 'Blanca Díaz', 'blanca.diaz@example.org', '734 542 509', '2026-10-15 09:27', 'Off-Switch Mist 50 ml', 2, 32.00, 'Madrid', 'true', 'true'),
  ('W-11126', 'Íñigo Pérez', 'inigo.perez@example.org', '+34 700 36 76 07', '2026-07-18 21:52', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-11224', 'Javier Santos', 'javier.santos@example.com', '0034648374399', '2025-04-16 09:01', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10261', 'Laura González', 'Laura.gonzalez@example.com', '720171211', '2026-07-19 10:20', 'Off-Switch Mist 50 ml', 1, 16.00, 'Valladolid', 'false', 'false'),
  ('W-10384', 'Inés Núñez', ' ines.nunez32@example.org', '0034759072338', '2025-01-08 10:06', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10685', 'DANIEL GARCÍA', 'Daniel.garcia@correo.example', '664236897', '2025-04-18 22:40', 'Slow Body Oil 100 ml', 1, 34.00, 'Sevilla', 'true', 'false'),
  ('W-11227', 'Marta  Sánchez', 'marta.sanchez@mail.example', '+34 638 20 09 72', '2025-04-12 10:35', 'Ritual Kit', 2, 138.00, 'Madrid', 'false', 'false'),
  ('W-10413', 'NATALIA SERRANO', 'natalia.serrano@example.org', '', '2025-01-17 11:15', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-10057', 'Mario Jiménez', '', '788 028 873', '2026-04-01 11:37', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-10023', 'Andrea Diaz', 'andrea.diaz@mail.example', '744 798 030', '2026-05-16 21:03', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10673', 'Ainhoa Santos', 'ainhoa.santos@correo.example', '', '2025-05-31 23:57', 'Slow Body Oil 100 ml', 2, 68.00, 'Barcelona', 'true', 'false'),
  ('W-10435', 'Daniel Moreno', 'daniel.moreno4949.work@correo.example', '732 359 770', '2025-07-31 19:56', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10402', 'DANIEL ÁLVAREZ', 'daniel.alvarez@example.org', '', '2025-05-25 22:03', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10908', 'Elena Ramos', 'Elena.ramos@example.org', '711 919 507', '2026-03-30 23:26', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'true'),
  ('W-10757', 'RAQUEL SUÁREZ', 'raquel.suarez@example.org', '', '2025-08-11 20:04', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'false', 'false'),
  ('W-11119', 'Iván Castillo', 'ivan.castillo92@mail.example ', '610-074-400', '2026-06-27 09:38', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10637', 'Ainhoa Iglesias', 'ainhoa.iglesias24@correo.example', '0034795984566', '2025-05-28 15:12', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'true', 'false'),
  ('W-10337', 'Ainhoa Pérez', 'ainhoa.perez@correo.example', '785 768 540', '2024-09-12 09:50', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10625', 'Adrián Rubio', 'ADRIAN.RUBIO@EXAMPLE.COM', '603 089 709', '2026-07-29 19:54', 'Slow Body Oil 100 ml', 1, 34.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-10620', 'Marta Lozano', 'marta.lozano at example.com ', '', '2024-10-26 17:17', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Málaga', 'true', 'false'),
  ('W-10800', 'Carmen Martínez', 'carmen.martinez62@example.net', '0034744883078', '2025-12-10 23:18', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10193', 'Mario Cruz', 'mario.cruz14@example.com', '', '2025-06-04 16:22', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10241', 'Hugo Blanco', 'Hugo.blanco37@example.net', '', '2026-09-02 11:51', 'Night Balm 50 ml', 1, 28.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-10137', 'CARMEN RODRÍGUEZ', 'carmen.rodriguez@example.com', '727 849 818', '2024-12-17 11:09', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Barcelona', 'false', 'false'),
  ('W-11230', 'Andrea Iglesias', 'andrea.iglesias@mail.example', '628-330-983', '2025-10-19 16:20', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10727', 'JULIA GONZÁLEZ', 'julia.gonzalez90@example.com', '0034622101636', '2026-03-24 21:19', 'Ritual Kit', 2, 138.00, 'Madrid', 'false', 'false'),
  ('W-11017', 'Álvaro Rodríguez', 'alvaro.rodriguez@mail.example ', '', '2026-04-25 14:46', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Valladolid', 'false', 'false'),
  ('W-10324', 'Blanca Díaz', '', '734 542 509', '2026-08-21 16:42', 'Off-Switch Mist 50 ml', 2, 32.00, 'Madrid', 'true', 'false'),
  ('W-10014', 'Andrea Díaz', '', '744 798 030', '2024-11-03 16:29', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'false', 'false'),
  ('W-10079', 'Carmen Jimenez', 'carmen.jimenez@example.com', '', '2025-04-08 09:08', 'Slow Body Oil 100 ml', 1, 34.00, 'Bilbao', 'true', 'false'),
  ('W-10149', 'Carmen Rodríguez', 'carmen.rodriguez@example.com ', '727 849 818', '2026-09-02 14:56', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Barcelona', 'false', 'false'),
  ('W-10096', 'raquel romero', 'raquel.romero@example.com', '606 858 943', '2025-07-13 14:37', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-11133', 'Íñigo Pérez', ' inigo.perez9203.work@example.org', '+34 700 36 76 07', '2026-08-17 13:11', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-11194', 'Ruben Jimenez', '', '639597965', '2026-11-21 16:39', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Bilbao', 'false', 'false'),
  ('W-10646', 'Inés Alonso', 'Ines.alonso+shop@mail.example', '', '2026-10-14 20:48', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10795', 'MARIO FERNÁNDEZ', ' mario.fernandez at mail.example', '', '2026-10-25 21:56', 'Slow Body Oil 100 ml', 1, 34.00, 'Zaragoza', 'true', 'false'),
  ('W-10272', 'Jorge Cruz', 'JORGE.CRUZ@EXAMPLE.NET', '602-463-414', '2024-10-26 12:56', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-11218', 'Irene Sanz', 'irene.sanz@example.com', '734635425', '2025-09-10 16:01', 'Slow Body Oil 100 ml', 1, 34.00, 'Málaga', 'true', 'false'),
  ('W-10828', 'NEREA MARTÍN', 'Nerea.martin@mail.example', '', '2026-08-19 13:47', 'Slow Body Oil 100 ml', 1, 34.00, 'Valladolid', 'true', 'false'),
  ('W-10767', 'Jorge Ortega', '', '763 647 352', '2025-11-13 21:12', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'true'),
  ('W-10116', 'elena muñoz', 'elena.munoz@mail.example', '708 300 085', '2024-12-12 10:15', 'Ritual Kit', 1, 69.00, 'Pozuelo de Alarcón', 'true', 'true'),
  ('W-10788', 'Paula Lozano', 'paula.lozano@correo.example', '', '2026-06-26 13:14', 'Ritual Kit', 2, 138.00, 'Madrid', 'false', 'false'),
  ('W-10653', 'JAVIER FERNÁNDEZ', 'Javier.fernandez@example.com', '725-640-183', '2026-11-08 12:27', 'Ritual Kit', 1, 69.00, 'Bilbao', 'false', 'false'),
  ('W-11077', 'Irene Guerrero', 'IRENE.GUERRERO@MAIL.EXAMPLE', '', '2026-05-01 11:27', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10305', 'Inigo Alonso', 'inigo.alonso@mail.example', '', '2025-08-25 09:29', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'true', 'false'),
  ('W-11065', 'Gonzalo Diaz', ' gonzalo.diaz@example.net', '693-292-069', '2024-09-01 19:10', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'true', 'false'),
  ('W-11028', 'ANDRÉS MARÍN', 'ANDRES.MARIN@EXAMPLE.ORG', '0034679692361', '2026-06-17 15:51', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-11155', 'MIRIAM VÁZQUEZ', 'Miriam.vazquez@mail.example', '+34 760 83 19 07', '2026-05-16 10:13', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'false'),
  ('W-10966', 'Miriam Ortiz', 'miriam.ortiz@correo.example', '623 953 327', '2024-10-13 14:11', 'Night Balm 50 ml', 2, 56.00, 'Madrid', 'true', 'false'),
  ('W-10357', 'Natalia Cruz', 'Natalia.cruz82@example.com', '', '2026-12-08 16:01', 'Off-Switch Mist 50 ml', 2, 32.00, 'Madrid', 'false', 'false'),
  ('W-10278', 'Jorge Cruz', 'jorge.cruz@example.net', '602-463-414', '2025-05-30 21:57', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'true'),
  ('W-10981', 'Andrés Santos', 'andres.santos27@example.com', '', '2024-10-23 17:01', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10599', 'Ainhoa Alonso', 'Ainhoa.alonso@correo.example', '+34 754 49 34 58', '2024-10-27 18:18', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Sevilla', 'true', 'false'),
  ('W-11058', 'Daniel Prieto', 'daniel.prieto@example.net ', '0034705405327', '2026-07-22 12:43', 'Slow Body Oil 100 ml', 1, 34.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-10863', 'Claudia Domínguez', 'claudia.dominguez@example.net ', '', '2026-10-27 14:57', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'true', 'false'),
  ('W-10993', 'iván jiménez', 'IVAN.JIMENEZ@CORREO.EXAMPLE', '797 977 165', '2025-08-22 22:24', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Sevilla', 'false', 'false'),
  ('W-11068', 'Gonzalo Díaz', 'gonzalo.diaz@example.net', '693-292-069', '2025-06-06 18:17', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-11082', 'Miriam Hernández', '', '616-958-388', '2025-11-23 21:50', 'Night Balm 50 ml', 1, 28.00, 'Valladolid', 'true', 'true'),
  ('W-10819', 'NEREA MARTÍN', 'nerea.martin@mail.example', '', '2026-04-07 10:54', 'Ritual Kit', 1, 69.00, 'Valladolid', 'true', 'false'),
  ('W-10965', 'Paula  Sánchez', 'paula.sanchez@example.com', '', '2026-11-25 14:57', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10456', 'Noelia Rodríguez', 'noelia.rodriguez@correo.example', '640-117-033', '2026-05-31 18:09', 'Slow Body Oil 100 ml', 2, 68.00, 'Madrid', 'true', 'false'),
  ('W-10932', 'ÍÑIGO GIL', 'inigo.gil@example.com', '', '2026-09-23 13:00', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-11165', 'Nerea Domínguez', 'nerea.dominguez@mail.example', '', '2025-08-22 21:37', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-10654', 'Íñigo Cano', 'Inigo.cano@example.net', '722 968 570', '2026-04-11 20:47', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10308', 'ANDRÉS GARCÍA', 'andres.garcia@example.net', '', '2025-10-22 19:20', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10047', 'Raquel Morales', 'raquel.morales84@example.net', '', '2026-04-12 08:22', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Madrid', 'false', 'false'),
  ('W-10483', 'nerea serrano', 'NEREA.SERRANO@EXAMPLE.COM', '759486634', '2026-08-29 21:31', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'true'),
  ('W-10850', 'HUGO DELGADO', 'hugo.delgado2660.work@example.org', '755-700-315', '2025-12-05 09:27', 'Slow Body Oil 100 ml', 1, 34.00, 'Málaga', 'false', 'false'),
  ('W-10650', 'JAVIER FERNÁNDEZ', 'javier.fernandez@example.com', '725-640-183', '2026-06-11 11:20', 'Slow Body Oil 100 ml', 1, 34.00, 'Bilbao', 'false', 'false'),
  ('W-11078', 'Pablo Muñoz', 'pablo.munoz@example.com', '652-059-696', '2024-11-25 13:51', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Alcalá de Henares', 'true', 'false'),
  ('W-10976', 'CRISTINA RUIZ', 'cristina.ruiz@mail.example', '', '2026-01-11 22:23', 'Night Balm 50 ml', 1, 28.00, 'Sevilla', 'true', 'false'),
  ('W-10041', 'Rubén Cruz', 'Ruben.cruz54@example.com', '665386280', '2025-01-19 19:21', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'false', 'false'),
  ('W-10747', 'Elena Iglesias', 'Elena.iglesias@example.org', '+34 792 39 74 04', '2025-11-06 14:02', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10498', 'Inés Garrido', 'ines.garrido@example.org', '711-563-948', '2024-10-01 23:38', 'Night Balm 50 ml', 2, 56.00, 'Madrid', 'true', 'false'),
  ('W-10676', 'Lucia Suarez', 'Lucia.suarez@correo.example', '', '2026-10-06 23:37', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-10181', 'Lucia Lopez', 'lucia.lopez2@example.org', '703935302', '2026-06-20 16:52', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'true'),
  ('W-10486', 'Noelia Suárez', 'noelia.suarez@correo.example', '+34 722 24 32 67', '2026-03-03 21:05', 'Slow Body Oil 100 ml', 1, 34.00, 'Alcalá de Henares', 'false', 'false'),
  ('W-10913', 'nerea rubio', 'nerea.rubio77@correo.example ', '609-055-462', '2026-04-29 15:39', 'Slow Body Oil 100 ml', 1, 34.00, 'Valladolid', 'false', 'false'),
  ('W-10430', 'daniel moreno', 'daniel.moreno19@example.org', '732 359 770', '2024-10-11 10:38', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'false'),
  ('W-10387', 'Julia  Iglesias', 'julia.iglesias@example.org', '+34 748 41 11 76', '2025-09-13 11:27', 'Off-Switch Mist 50 ml', 1, 16.00, 'Valencia', 'true', 'false'),
  ('W-10063', 'Tomas Diaz', 'tomas.diaz@example.net', '674-045-207', '2025-05-18 18:56', 'Ritual Kit', 1, 69.00, 'Málaga', 'false', 'false'),
  ('W-11008', 'LUCÍA MORENO', 'lucia.moreno43@example.org ', '', '2025-08-09 12:00', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10874', 'Elena Castillo', ' elena.castillo@example.com', '', '2025-08-07 08:03', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10160', 'Álvaro Vázquez', 'ALVARO.VAZQUEZ@EXAMPLE.NET', '733 183 463', '2026-05-15 09:22', 'Slow Body Oil 100 ml', 1, 34.00, 'Getafe', 'true', 'true'),
  ('W-10529', 'Adrian Alonso', 'adrian.alonso56@example.org', '665067596', '2024-10-23 22:47', 'Off-Switch Mist 50 ml', 1, 16.00, 'Bilbao', 'false', 'false'),
  ('W-10708', 'Iván Domínguez', 'IVAN.DOMINGUEZ@EXAMPLE.ORG', '0034766953916', '2026-11-24 15:06', 'Night Balm 50 ml', 1, 28.00, 'Valencia', 'false', 'true'),
  ('W-10168', 'Maria Alonso', 'maria.alonso41@example.net ', '781-643-811', '2024-11-17 20:56', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'true', 'false'),
  ('W-10005', 'Beatriz Prieto', 'beatriz.prieto83@example.org', '+34 700 29 75 79', '2024-11-21 12:36', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Barcelona', 'true', 'false'),
  ('W-11001', 'Cristina Díaz', 'cristina.diaz@example.com', '', '2026-06-24 22:25', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Pozuelo de Alarcón', 'false', 'false'),
  ('W-10674', 'Lucia Suarez', 'lucia.suarez@correo.example ', '', '2026-02-16 09:04', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-10219', 'Miriam López', ' miriam.lopez@example.org', '+34 787 59 11 15', '2025-09-28 08:27', 'Slow Body Oil 100 ml', 2, 68.00, 'Valencia', 'false', 'false'),
  ('W-11178', 'Ruben Gonzalez', 'ruben.gonzalez@correo.example', '0034626772961', '2026-08-18 22:08', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'true'),
  ('W-10409', 'Sara Castro', 'sara.castro43@mail.example', '0034678391350', '2025-02-20 14:20', 'Ritual Kit', 1, 69.00, 'Barcelona', 'false', 'false'),
  ('W-11176', 'Javier Díaz', '', '0034768507808', '2026-12-03 08:29', 'Ritual Kit', 1, 69.00, 'Pozuelo de Alarcón', 'false', 'false'),
  ('W-10556', 'marcos martínez', ' marcos.martinez@example.org', '', '2026-02-24 13:20', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Getafe', 'true', 'false'),
  ('W-10436', 'daniel moreno', 'daniel.moreno4949.work@correo.example', '732 359 770', '2026-09-02 22:37', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'true'),
  ('W-10731', 'julia gonzález', 'julia.gonzalez90@example.com ', '0034622101636', '2026-10-13 20:26', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10647', 'SARA PRIETO', 'sara.prieto@correo.example ', '0034781562699', '2026-10-20 14:59', 'Ritual Kit', 1, 69.00, 'Alcalá de Henares', 'true', 'false'),
  ('W-10394', 'Victoria Prieto', 'victoria.prieto@example.net', '788-359-044', '2024-12-31 12:13', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10259', 'Laura González', 'laura.gonzalez@example.com ', '720171211', '2026-06-12 15:53', 'Slow Body Oil 100 ml', 1, 34.00, 'Valladolid', 'false', 'false'),
  ('W-10829', 'NEREA MARTÍN', 'nerea.martin@mail.example', '', '2026-10-10 17:29', 'Slow Body Oil 100 ml', 1, 34.00, 'Valladolid', 'true', 'false'),
  ('W-10054', 'MARIO JIMÉNEZ', 'Mario.jimenez@correo.example', '788 028 873', '2025-05-18 17:29', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'true'),
  ('W-10299', 'María Torres', 'maria.torres@mail.example ', '713-746-269', '2025-09-16 23:03', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-11139', 'Gonzalo Gil', 'GONZALO.GIL9635.WORK@EXAMPLE.ORG', '0034765270663', '2026-10-01 13:45', 'Off-Switch Mist 50 ml', 2, 32.00, 'Valladolid', 'true', 'true'),
  ('W-10392', 'Marta Méndez', ' marta.mendez@example.org', '', '2026-04-05 18:32', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Alcalá de Henares', 'false', 'false'),
  ('W-10705', 'Ivan Dominguez', '', '0034766953916', '2026-11-10 17:48', 'Slow Body Oil 100 ml', 1, 34.00, 'Valencia', 'false', 'false'),
  ('W-11136', 'Gonzalo Gil', 'Gonzalo.gil@example.net', '0034765270663', '2025-09-22 14:00', 'Ritual Kit', 1, 69.00, 'Valladolid', 'true', 'false'),
  ('W-10189', 'Patricia Domínguez', 'patricia.dominguez94@correo.example', '780-492-133', '2026-07-18 20:06', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'true', 'false'),
  ('W-10118', 'Elena Muñoz', 'elena.munoz4852.work@mail.example', '708 300 085', '2025-03-12 10:34', 'Ritual Kit', 1, 69.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-10584', 'Silvia Méndez', 'Silvia.mendez@correo.example', '675-785-803', '2026-07-10 14:25', 'Slow Body Oil 100 ml', 1, 34.00, 'Barcelona', 'false', 'true'),
  ('W-10172', 'Tomás Castro', 'tomas.castro@example.net ', '783442736', '2026-11-09 12:15', 'Slow Body Oil 100 ml', 1, 34.00, 'Barcelona', 'true', 'true'),
  ('W-10694', 'Andres Rubio', 'ANDRES.RUBIO@EXAMPLE.ORG', '0034666133055', '2026-10-10 16:03', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10781', 'Pablo Navarro', 'PABLO.NAVARRO@EXAMPLE.NET', '', '2026-10-10 19:28', 'Ritual Kit', 1, 69.00, 'Valencia', 'true', 'false'),
  ('W-10178', 'Lucía López', 'LUCIA.LOPEZ2@EXAMPLE.ORG', '703935302', '2025-12-05 21:45', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10831', 'Nerea Martín', 'NEREA.MARTIN@MAIL.EXAMPLE', '', '2026-11-01 16:15', 'Slow Body Oil 100 ml', 1, 34.00, 'Valladolid', 'true', 'false'),
  ('W-11011', 'Lucía Moreno', 'LUCIA.MORENO43@EXAMPLE.ORG', '', '2025-08-11 22:27', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10875', 'Elena Castillo', 'elena.castillo@example.com ', '', '2025-09-30 09:33', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-10479', 'Inés Gutiérrez', 'ines.gutierrez@mail.example', '700 928 503', '2025-07-22 12:01', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10105', 'Andrea Ortiz', 'ANDREA.ORTIZ@CORREO.EXAMPLE', '634-447-120', '2026-03-23 12:19', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-11134', 'Íñigo  Pérez', 'inigo.perez9203.work@example.org', '+34 700 36 76 07', '2026-10-05 21:34', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'true'),
  ('W-10538', 'Patricia Hernández', 'patricia.hernandez@example.org', '', '2025-07-16 20:20', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'true', 'false'),
  ('W-10466', 'Andres Vazquez', '', '649678453', '2026-04-18 08:34', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'false'),
  ('W-10825', 'Nerea Martín', 'nerea.martin@mail.example ', '', '2026-06-13 20:39', 'Off-Switch Mist 50 ml', 1, 16.00, 'Valladolid', 'true', 'false'),
  ('W-10092', 'raquel romero', 'raquel.romero@example.com', '606 858 943', '2025-03-16 10:31', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10400', 'Gonzalo Vázquez', 'gonzalo.vazquez@example.net', '', '2026-11-20 10:00', 'Night Balm 50 ml', 2, 56.00, 'Valencia', 'true', 'false'),
  ('W-10354', 'Natalia Cruz', 'natalia.cruz82@example.com ', '', '2026-07-13 21:13', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-11016', 'Irene Martínez', 'IRENE.MARTINEZ@EXAMPLE.ORG', '758-914-869', '2025-12-27 18:06', 'Night Balm 50 ml', 1, 28.00, 'Pozuelo de Alarcón', 'false', 'true'),
  ('W-10170', 'Lucía Muñoz', 'lucia.munoz27@example.net ', '652-498-735', '2026-08-24 22:47', 'Slow Body Oil 100 ml', 1, 34.00, 'Barcelona', 'true', 'false'),
  ('W-10520', 'Laura Guerrero', 'Laura.guerrero68@mail.example', '+34 759 89 48 17', '2026-04-21 12:44', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'false', 'false'),
  ('W-10128', 'Julia Prieto', 'julia.prieto@example.com', '', '2025-10-14 22:03', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'false', 'false'),
  ('W-10590', 'Julia Martínez', 'julia.martinez@example.com', '+34 649 34 10 23', '2026-02-10 15:06', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'true'),
  ('W-11114', 'GONZALO JIMÉNEZ', 'gonzalo.jimenez+shop@example.net', '774 318 477', '2025-10-15 23:42', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Getafe', 'false', 'true'),
  ('W-10802', 'Carmen Martinez', 'carmen.martinez62@example.net', '0034744883078', '2025-12-30 12:31', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10859', 'Claudia  Domínguez', 'claudia.dominguez@example.net', '', '2026-10-18 15:24', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10987', 'Andres Santos', 'andres.santos27@example.com ', '', '2025-12-26 08:40', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10209', 'Óscar Núñez', 'oscar.nunez@example.net', '683-123-076', '2025-11-15 12:35', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10808', 'Carmen Martínez', 'carmen.martinez62@example.net', '0034744883078', '2026-01-08 22:12', 'Off-Switch Mist 50 ml', 2, 32.00, 'Madrid', 'false', 'true'),
  ('W-10953', 'RUBÉN SANTOS', 'Ruben.santos@example.net', '+34 600 19 93 36', '2025-07-08 17:19', 'Slow Body Oil 100 ml', 2, 68.00, 'Bilbao', 'true', 'false'),
  ('W-10948', 'Rubén Serrano', ' ruben.serrano@example.net', '631-994-688', '2026-10-03 08:06', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'true'),
  ('W-10980', 'ÁLVARO GARRIDO', 'alvaro.garrido@example.org', '+34 630 27 23 78', '2025-07-06 18:44', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-11101', 'Natalia Pérez', 'natalia.perez@mail.example ', '0034731579265', '2026-01-09 13:33', 'Slow Body Oil 100 ml', 1, 34.00, 'Málaga', 'true', 'false'),
  ('W-10634', 'Paula Martínez', 'Paula.martinez49@example.com', '0034640233034', '2026-04-05 12:12', 'Night Balm 50 ml', 1, 28.00, 'Getafe', 'true', 'false'),
  ('W-10480', 'INÉS GUTIÉRREZ', 'ines.gutierrez@mail.example', '700 928 503', '2025-08-29 13:24', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Madrid', 'false', 'false'),
  ('W-10163', 'Alvaro Vazquez', 'alvaro.vazquez@example.net ', '733 183 463', '2026-09-23 21:56', 'Slow Body Oil 100 ml', 1, 34.00, 'Getafe', 'true', 'false'),
  ('W-10859', 'Claudia  Domínguez', 'claudia.dominguez@example.net', '', '2026-10-18 15:24', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10740', 'Julia Nunez', 'julia.nunez@example.com', '0034627044949', '2026-06-01 12:57', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-11169', 'beatriz díaz', 'beatriz.diaz69@mail.example', '', '2026-04-30 11:06', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10692', 'Andrés Rubio', 'Andres.rubio@example.org', '0034666133055', '2026-08-21 09:25', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Madrid', 'false', 'false'),
  ('W-11055', 'Inés Prieto', 'Ines.prieto95@example.com', '780-604-607', '2025-08-03 14:55', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Bilbao', 'true', 'false'),
  ('W-10883', 'ELENA CASTILLO', 'elena.castillo@example.com', '', '2026-10-17 17:02', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10062', 'Tomas Diaz', 'tomas.diaz@example.net', '674-045-207', '2025-05-16 20:35', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Málaga', 'false', 'false'),
  ('W-11209', 'natalia santos', 'natalia.santos@example.net', '794 754 485', '2026-07-08 19:20', 'Off-Switch Mist 50 ml', 1, 16.00, 'Zaragoza', 'true', 'false'),
  ('W-10419', 'RUBÉN DOMÍNGUEZ', 'RUBEN.DOMINGUEZ@EXAMPLE.ORG', '', '2025-08-10 20:12', 'Night Balm 50 ml', 1, 28.00, 'Barcelona', 'true', 'false'),
  ('W-10597', 'Andrea Medina', 'andrea.medina@example.com', '', '2025-07-24 20:13', 'Slow Body Oil 100 ml', 1, 34.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-10783', 'Paula Hernández', 'PAULA.HERNANDEZ88@MAIL.EXAMPLE', '670303182', '2024-09-06 11:35', 'Slow Body Oil 100 ml', 1, 34.00, 'Valladolid', 'false', 'false'),
  ('W-11181', 'Ruben Gonzalez', '', '0034626772961', '2026-10-13 22:08', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10156', 'Álvaro Vázquez', '', '733 183 463', '2025-08-08 14:29', 'Ritual Kit', 1, 69.00, 'Getafe', 'true', 'true'),
  ('W-10869', 'Elena Castillo', 'Elena.castillo@example.com', '', '2024-12-17 18:54', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10565', 'SERGIO MARTÍN', 'sergio.martin@example.net ', '+34 748 77 87 98', '2024-12-27 15:41', 'Ritual Kit', 1, 69.00, 'Valencia', 'true', 'false'),
  ('W-10117', 'ELENA MUÑOZ', 'elena.munoz@mail.example', '708 300 085', '2024-12-17 23:37', 'Off-Switch Mist 50 ml', 1, 16.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-10343', 'Nerea Prieto', 'NEREA.PRIETO@EXAMPLE.NET', '0034772501258', '2025-04-28 18:34', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'true'),
  ('W-10252', 'Laura González', ' laura.gonzalez@example.com', '720171211', '2024-09-25 08:28', 'Slow Body Oil 100 ml', 1, 34.00, 'Valladolid', 'false', 'false'),
  ('W-10019', 'Andrea Díaz', 'andrea.diaz@mail.example', '744 798 030', '2025-07-10 18:04', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'true'),
  ('W-11071', 'Gonzalo Diaz', 'gonzalo.diaz@example.net', '693-292-069', '2025-06-25 23:13', 'Off-Switch Mist 50 ml', 1, 16.00, 'Madrid', 'true', 'false'),
  ('W-10660', 'Elena Guerrero', 'elena.guerrero+shop@example.org ', '715 384 020', '2026-09-27 12:27', 'Ritual Kit', 2, 138.00, 'Madrid', 'false', 'false'),
  ('W-10512', 'Laura Guerrero', 'LAURA.GUERRERO68@MAIL.EXAMPLE', '+34 759 89 48 17', '2024-11-15 11:16', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10906', 'Elena Ramos', 'elena.ramos@example.org ', '711 919 507', '2026-03-27 10:12', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10231', 'Óscar Muñoz', 'Oscar.munoz@example.com', '648 755 895', '2025-09-10 09:20', 'Slow Body Oil 100 ml', 2, 68.00, 'Madrid', 'true', 'false'),
  ('W-10804', 'Carmen Martinez', 'carmen.martinez62@example.net', '0034744883078', '2026-01-07 16:01', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10723', 'Adrián  Sanz', 'adrian.sanz@example.com ', '', '2026-09-07 21:47', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10460', 'Andrés Vázquez', 'andres.vazquez98@example.net', '649678453', '2024-10-18 18:29', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10445', 'Noelia Rodríguez', 'NOELIA.RODRIGUEZ@CORREO.EXAMPLE', '640-117-033', '2025-06-18 19:06', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'true'),
  ('W-10028', 'Inés  Méndez', 'ines.mendez99@mail.example', '766-470-215', '2025-03-29 18:21', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Valencia', 'false', 'true'),
  ('W-11173', 'Alba Moreno', 'alba.moreno@example.com ', '661-297-050', '2026-08-19 22:16', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10682', 'NATALIA GÓMEZ', 'natalia.gomez@example.com', '', '2026-11-25 20:17', 'Ritual Kit', 1, 69.00, 'Sevilla', 'false', 'false'),
  ('W-10626', 'Adrián Rubio', 'adrian.rubio@example.com', '603 089 709', '2026-12-08 18:12', 'Off-Switch Mist 50 ml', 1, 16.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-11051', 'Noelia Munoz', 'noelia.munoz@mail.example ', '+34 758 36 07 38', '2025-12-18 18:29', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-10003', 'Beatriz Prieto', 'beatriz.prieto83@example.org', '+34 700 29 75 79', '2024-10-14 13:49', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Barcelona', 'true', 'false'),
  ('W-10660', 'Elena Guerrero', 'elena.guerrero+shop@example.org ', '715 384 020', '2026-09-27 12:27', 'Ritual Kit', 2, 138.00, 'Madrid', 'false', 'false'),
  ('W-10380', 'INÉS NÚÑEZ', ' ines.nunez32@example.org', '0034759072338', '2024-09-03 08:01', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Madrid', 'true', 'false'),
  ('W-10618', 'ROCÍO HERNÁNDEZ', 'Rocio.hernandez@example.com', '+34 773 52 08 14', '2026-11-23 22:31', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Madrid', 'true', 'false'),
  ('W-10611', 'MIRIAM CORTÉS', 'miriam.cortes@example.com', '628-260-494', '2025-09-13 10:33', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'false'),
  ('W-10700', 'Raquel Núñez', 'Raquel.nunez@correo.example', '760 146 742', '2024-12-08 10:02', 'Slow Body Oil 100 ml', 2, 68.00, 'Alcalá de Henares', 'false', 'false'),
  ('W-10664', 'Rocio Jimenez', 'rocio.jimenez@mail.example', '', '2026-09-03 20:03', 'Ritual Kit', 2, 138.00, 'Madrid', 'true', 'false'),
  ('W-10741', 'Oscar Gomez', 'OSCAR.GOMEZ8@MAIL.EXAMPLE', '+34 707 43 66 75', '2026-07-11 23:15', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10366', 'Carmen Núñez', 'CARMEN.NUNEZ55@CORREO.EXAMPLE', '658949397', '2026-12-01 17:56', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-10403', 'Daniel Serrano', 'daniel.serrano@correo.example', '', '2026-09-26 19:39', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-10509', 'Julia Díaz', 'Julia.diaz at mail.example', '', '2025-08-19 08:35', 'Ritual Kit', 1, 69.00, 'Bilbao', 'true', 'false'),
  ('W-10775', 'Pablo Navarro', 'pablo.navarro@example.net', '', '2026-07-20 17:20', 'Ritual Kit', 1, 69.00, 'Valencia', 'true', 'false'),
  ('W-10754', 'Raquel Suárez', 'Raquel.suarez@example.org', '', '2025-07-30 10:16', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10910', 'Elena  Ramos', 'elena.ramos@example.org', '711 919 507', '2026-04-21 20:50', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'true'),
  ('W-11215', 'Sergio Cortés', 'sergio.cortes@example.net', '+34 637 53 23 88', '2026-07-16 15:49', 'Ritual Kit', 1, 69.00, 'Pozuelo de Alarcón', 'false', 'true'),
  ('W-10936', 'Daniel Garrido', 'daniel.garrido@correo.example', '', '2026-09-26 10:33', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10688', 'Andres Rubio', 'andres.rubio@example.org', '0034666133055', '2026-03-14 08:50', 'Night Balm 50 ml', 2, 56.00, 'Madrid', 'false', 'false'),
  ('W-11097', 'Óscar Moreno', 'oscar.moreno@example.net ', '+34 673 52 10 51', '2026-10-26 13:49', 'Slow Body Oil 100 ml', 1, 34.00, 'Valencia', 'true', 'true'),
  ('W-10507', 'Julia  Díaz', 'Julia.diaz@mail.example', '', '2024-12-29 08:37', 'Slow Body Oil 100 ml', 1, 34.00, 'Bilbao', 'true', 'false'),
  ('W-10997', 'Cristina Díaz', 'Cristina.diaz@example.com', '', '2025-02-01 19:24', 'Ritual Kit', 1, 69.00, 'Pozuelo de Alarcón', 'false', 'false'),
  ('W-10867', 'Sara Hernández', 'sara.hernandez@example.org', '+34 631 85 80 75', '2026-05-06 11:40', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'false', 'false'),
  ('W-10458', 'Noelia Rodríguez', 'noelia.rodriguez@correo.example', '640-117-033', '2026-09-15 13:19', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10385', 'Ines Nunez', 'ines.nunez32@example.org', '0034759072338', '2025-07-10 21:05', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-11188', 'Rubén Jiménez', 'RUBEN.JIMENEZ@MAIL.EXAMPLE', '639597965', '2026-10-25 09:35', 'Slow Body Oil 100 ml', 1, 34.00, 'Bilbao', 'false', 'false'),
  ('W-10644', 'Inés Alonso', 'ines.alonso@mail.example', '', '2025-12-04 18:55', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-11053', 'Noelia Muñoz', 'noelia.munoz@mail.example', '+34 758 36 07 38', '2026-02-15 14:56', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'true'),
  ('W-11160', 'NEREA DOMÍNGUEZ', 'nerea.dominguez@mail.example', '', '2025-05-25 14:39', 'Night Balm 50 ml', 1, 28.00, 'Madrid', 'true', 'false'),
  ('W-10748', 'ELENA IGLESIAS', 'elena.iglesias@example.org', '+34 792 39 74 04', '2026-02-23 22:49', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'true'),
  ('W-11152', 'Miriam Vázquez', 'miriam.vazquez@mail.example', '+34 760 83 19 07', '2026-04-25 21:49', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'false', 'false'),
  ('W-10734', 'NOELIA GARCÍA', 'noelia.garcia@example.net', '0034683754013', '2026-07-07 21:49', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'true'),
  ('W-10787', 'Paula Lozano', 'PAULA.LOZANO@CORREO.EXAMPLE', '', '2026-04-07 23:08', 'Ritual Kit', 1, 69.00, 'Madrid', 'false', 'false'),
  ('W-10594', 'IRENE DELGADO', 'Irene.delgado1@mail.example', '', '2026-02-21 16:24', 'Night Balm 50 ml', 1, 28.00, 'Barcelona', 'false', 'false'),
  ('W-10888', 'javier castro', 'Javier.castro@mail.example', '+34 774 22 72 40', '2026-11-01 21:50', 'Off-Switch Mist 50 ml', 1, 16.00, 'Zaragoza', 'true', 'false'),
  ('W-11044', 'Raquel Méndez', 'raquel.mendez1148.work@example.com', '+34 768 51 25 00', '2026-02-11 11:06', 'Ritual Kit', 1, 69.00, 'Madrid', 'true', 'false'),
  ('W-10944', 'Rubén Serrano', 'RUBEN.SERRANO@EXAMPLE.NET', '631-994-688', '2026-09-02 11:17', 'Unplug Shower Oil 200 ml', 2, 38.00, 'Madrid', 'true', 'false'),
  ('W-10358', 'Carmen Nunez', 'carmen.nunez55@correo.example', '658949397', '2025-04-22 19:25', 'Slow Body Oil 100 ml', 1, 34.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-10789', 'Paula Lozano', 'PAULA.LOZANO@CORREO.EXAMPLE', '', '2026-09-28 19:18', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10184', 'Patricia Domínguez', '', '780-492-133', '2025-07-27 20:11', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10791', 'Paula Lozano', 'paula.lozano@correo.example ', '', '2026-09-28 20:13', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'false', 'false'),
  ('W-10441', 'Gonzalo Lozano', 'gonzalo.lozano@example.net', '', '2026-09-22 19:53', 'Night Balm 50 ml', 1, 28.00, 'Pozuelo de Alarcón', 'true', 'false'),
  ('W-11085', 'ainhoa lozano', 'Ainhoa.lozano43@correo.example', '+34 678 11 28 38', '2024-10-14 23:38', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'true'),
  ('W-10370', 'Silvia  Ramírez', 'silvia.ramirez82@example.org', '699-796-248', '2024-10-24 20:24', 'Slow Body Oil 100 ml', 1, 34.00, 'Madrid', 'true', 'false'),
  ('W-10678', 'Irene Prieto', 'irene.prieto38@example.net ', '772-873-929', '2025-12-20 12:44', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Pozuelo de Alarcón', 'false', 'false'),
  ('W-10940', 'Hugo Rodríguez', 'hugo.rodriguez@example.com', '620 856 685', '2026-08-15 13:01', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Madrid', 'true', 'false'),
  ('W-10124', 'RAQUEL SANZ', 'raquel.sanz@example.org', '751-542-230', '2026-11-05 23:01', 'Slow Body Oil 100 ml', 1, 34.00, 'Málaga', 'false', 'false'),
  ('W-10543', 'Ainhoa Marín', 'Ainhoa.marin@example.com', '', '2025-05-14 11:59', 'Unplug Shower Oil 200 ml', 1, 19.00, 'Alcalá de Henares', 'false', 'false')
) v(order_id, customer_name, email, phone, ordered_at, product, qty, amount_eur, shipping_city, accepts_marketing, sms_optin)
where not exists (select 1 from src_web_orders);

insert into src_quiz_signups (signup_id, first_name, email, quiz_result, newsletter_optin, signed_up_on, utm_source, unsubscribed_on)
select * from (values
  ('Q-5001', 'Laura', 'Laura.castro@mail.example', 'Unplug', 'yes', '2024-11-28', 'instagram', ''),
  ('Q-5002', 'Nerea', 'nerea.mendez@example.net', 'Unplug', 'no', '2026-02-15', 'direct', ''),
  ('Q-5003', 'Carmen', 'carmen.prieto@example.com', 'Slow down', 'yes', '2025-09-16', 'newsletter', ''),
  ('Q-5004', 'Sergio', 'sergio.molina@example.com', 'Seal', 'yes', '2024-12-23', 'newsletter', ''),
  ('Q-5005', 'Diego', 'diego.ortega@example.com', 'Seal', 'no', '2026-07-29', 'referral', ''),
  ('Q-5006', 'Rocío', 'Rocio.dominguez@correo.example', 'Slow down', 'no', '2024-12-26', 'newsletter', ''),
  ('Q-5007', 'Rocío', 'Rocio.navarro@example.org', 'Scent', 'yes', '2025-02-15', 'instagram', ''),
  ('Q-5008', 'Julia', ' julia.sanchez@correo.example', 'Scent', 'yes', '2024-04-04', 'direct', ''),
  ('Q-5009', 'Jorge', 'Jorge.castro@example.net', 'Slow down', 'yes', '2024-07-27', 'google', ''),
  ('Q-5010', 'Pablo', 'pablo.mendez@example.com', 'Slow down', 'no', '2025-07-30', 'referral', ''),
  ('Q-5011', 'Marcos', 'marcos.gomez@correo.example', 'Unplug', 'yes', '2026-04-13', 'newsletter', '2026-09-06'),
  ('Q-5012', 'Jorge', 'Jorge.morales39@example.net', 'Slow down', 'yes', '2024-09-27', 'instagram', ''),
  ('Q-5013', 'María', 'maria.delgado@correo.example ', 'Unplug', 'no', '2026-11-23', 'instagram', ''),
  ('Q-5014', 'Tomás', 'tomas.cruz@mail.example ', 'Scent', 'no', '2024-11-02', 'referral', ''),
  ('Q-5015', 'Noelia', ' noelia.iglesias@mail.example', 'Unplug', 'yes', '2025-09-06', 'google', ''),
  ('Q-5016', 'Hugo', 'hugo.guerrero@example.org', 'Seal', 'yes', '2025-03-30', 'instagram', ''),
  ('Q-5017', 'Sofía', 'sofia.mendez@example.com', 'Unplug', 'yes', '2024-05-21', 'newsletter', ''),
  ('Q-5018', 'Elena', 'elena.alvarez@example.org', 'Unplug', 'yes', '2024-08-07', 'referral', ''),
  ('Q-5019', 'Marta', 'marta.ortiz76@correo.example', 'Unplug', 'no', '2025-06-18', 'newsletter', ''),
  ('Q-5020', 'Cristina', 'cristina.moreno@example.com', 'Unplug', 'no', '2026-08-13', 'newsletter', ''),
  ('Q-5021', 'Nerea', 'nerea.medina@correo.example', 'Scent', 'no', '2024-09-20', 'referral', ''),
  ('Q-5022', 'Marcos', ' marcos.blanco@mail.example', 'Slow down', 'yes', '2026-05-23', 'google', ''),
  ('Q-5023', 'Raquel', 'raquel.iglesias@example.net ', 'Seal', 'yes', '2026-09-05', 'tiktok', ''),
  ('Q-5024', 'Adrián', 'Adrian.garrido@example.net', 'Slow down', 'yes', '2025-12-02', 'instagram', ''),
  ('Q-5025', 'Raquel', 'raquel.prieto39@correo.example', 'Unplug', 'yes', '2025-09-21', 'tiktok', '2025-11-17'),
  ('Q-5026', 'Ainhoa', 'ainhoa.serrano79@example.com ', 'Unplug', 'yes', '2026-09-22', 'tiktok', ''),
  ('Q-5027', 'Mario', 'mario.moreno@correo.example', 'Scent', 'yes', '2025-06-24', 'instagram', ''),
  ('Q-5028', 'Carmen', 'CARMEN.FERNANDEZ53@EXAMPLE.COM', 'Scent', 'yes', '2025-11-11', 'google', ''),
  ('Q-5029', 'Paula', 'PAULA.GARCIA@MAIL.EXAMPLE', 'Seal', 'yes', '2024-11-23', 'google', '2025-10-27'),
  ('Q-5030', 'Tomás', 'tomas.gil@example.com', 'Scent', 'yes', '2025-05-22', 'newsletter', ''),
  ('Q-5031', 'Álvaro', 'alvaro.jimenez@mail.example', 'Seal', 'yes', '2025-10-05', 'newsletter', ''),
  ('Q-5032', 'Blanca', 'Blanca.mendez@example.net', 'Scent', 'no', '2025-02-17', 'direct', ''),
  ('Q-5033', 'Elena', 'elena.ortiz@example.com', 'Seal', 'yes', '2025-02-11', 'instagram', ''),
  ('Q-5034', 'Claudia', 'Claudia.alonso@example.net', 'Slow down', 'no', '2026-02-18', 'google', ''),
  ('Q-5035', 'Natalia', 'natalia.martinez@example.net', 'Scent', 'yes', '2024-10-29', 'direct', ''),
  ('Q-5036', 'Miriam', 'MIRIAM.ORTEGA@MAIL.EXAMPLE', 'Scent', 'yes', '2024-06-16', 'google', ''),
  ('Q-5037', 'Victoria', 'victoria.gutierrez@example.com', 'Unplug', 'no', '2025-10-08', 'newsletter', ''),
  ('Q-5038', 'Andrea', 'andrea.santos@example.org', 'Unplug', 'yes', '2026-06-05', 'tiktok', ''),
  ('Q-5039', 'Tomás', 'tomas.moreno@example.com', 'Scent', 'yes', '2025-09-18', 'google', ''),
  ('Q-5040', 'Blanca', 'blanca.suarez@mail.example', 'Seal', 'yes', '2026-01-17', 'google', ''),
  ('Q-5041', 'Inés', 'ines.santos22@example.org', 'Seal', 'yes', '2026-09-14', 'direct', '2026-10-15'),
  ('Q-5042', 'Irene', 'irene.lozano@mail.example', 'Scent', 'yes', '2025-09-28', 'referral', ''),
  ('Q-5043', 'Andrés', 'Andres.sanz@correo.example', 'Seal', 'yes', '2025-06-17', 'referral', ''),
  ('Q-5044', 'Paula', 'paula.ramos52@correo.example ', 'Scent', 'yes', '2026-07-31', 'newsletter', ''),
  ('Q-5045', 'Íñigo', 'INIGO.TORRES@MAIL.EXAMPLE', 'Scent', 'yes', '2026-04-19', 'tiktok', ''),
  ('Q-5046', 'Hugo', 'hugo.sanchez@example.com', 'Slow down', 'yes', '2025-09-03', 'newsletter', ''),
  ('Q-5047', 'Blanca', 'BLANCA.HERNANDEZ72@EXAMPLE.NET', 'Slow down', 'yes', '2026-11-11', 'direct', ''),
  ('Q-5048', 'Raquel', 'raquel.martin@example.net', 'Unplug', 'no', '2024-05-22', 'tiktok', ''),
  ('Q-5049', 'Mario', ' mario.alonso@example.com', 'Unplug', 'yes', '2026-10-19', 'tiktok', ''),
  ('Q-5050', 'Andrés', 'andres.romero@example.net', 'Unplug', 'yes', '2026-07-25', 'direct', ''),
  ('Q-5051', 'Diego', 'diego.dominguez@example.net ', 'Unplug', 'no', '2025-12-18', 'tiktok', ''),
  ('Q-5052', 'Raquel', 'raquel.cano31@example.com', 'Unplug', 'no', '2024-05-22', 'newsletter', ''),
  ('Q-5053', 'Blanca', 'Blanca.martin@mail.example', 'Scent', 'no', '2026-06-21', 'tiktok', ''),
  ('Q-5054', 'Elena', ' elena.perez84@example.org', 'Scent', 'yes', '2024-10-28', 'tiktok', ''),
  ('Q-5055', 'Alba', 'alba.jimenez@correo.example', 'Slow down', 'yes', '2024-05-19', 'instagram', ''),
  ('Q-5056', 'Irene', 'Irene.iglesias@mail.example', 'Scent', 'no', '2025-04-17', 'google', ''),
  ('Q-5057', 'Javier', ' javier.jimenez@example.org', 'Slow down', 'no', '2024-10-06', 'tiktok', ''),
  ('Q-5058', 'Diego', 'diego.sanz34@example.com', 'Scent', 'yes', '2025-08-02', 'tiktok', ''),
  ('Q-5059', 'Raquel', 'RAQUEL.MOLINA@EXAMPLE.ORG', 'Slow down', 'yes', '2024-08-19', 'referral', ''),
  ('Q-5060', 'Blanca', 'blanca.garcia@example.net', 'Slow down', 'yes', '2025-09-10', 'instagram', ''),
  ('Q-5061', 'Daniel', 'daniel.marin6@example.net ', 'Seal', 'yes', '2026-01-23', 'tiktok', ''),
  ('Q-5062', 'Gonzalo', 'GONZALO.GARCIA@MAIL.EXAMPLE', 'Slow down', 'yes', '2024-07-17', 'referral', ''),
  ('Q-5063', 'Pablo', 'PABLO.LOPEZ@EXAMPLE.COM', 'Seal', 'yes', '2024-10-29', 'newsletter', ''),
  ('Q-5064', 'Iván', 'ivan.ortiz@example.net', 'Seal', 'yes', '2025-05-11', 'direct', ''),
  ('Q-5065', 'María', 'Maria.castillo@correo.example', 'Unplug', 'yes', '2025-09-25', 'instagram', ''),
  ('Q-5066', 'Lucía', 'lucia.castro69@example.org', 'Seal', 'yes', '2026-01-05', 'instagram', ''),
  ('Q-5067', 'María', 'MARIA.RUBIO@EXAMPLE.ORG', 'Unplug', 'yes', '2025-06-08', 'newsletter', ''),
  ('Q-5068', 'Alba', 'alba.gonzalez3@example.com', 'Seal', 'no', '2024-03-17', 'google', ''),
  ('Q-5069', 'Raquel', 'raquel.fernandez@example.org ', 'Unplug', 'yes', '2025-06-28', 'tiktok', ''),
  ('Q-5070', 'Álvaro', 'alvaro.molina58@example.org', 'Slow down', 'yes', '2025-04-27', 'newsletter', ''),
  ('Q-5071', 'Rubén', 'ruben.sanchez@example.org', 'Unplug', 'no', '2025-06-13', 'tiktok', ''),
  ('Q-5072', 'Blanca', 'BLANCA.FERNANDEZ@CORREO.EXAMPLE', 'Scent', 'yes', '2025-09-16', 'google', '2026-06-03'),
  ('Q-5073', 'Patricia', 'Patricia.cano@correo.example', 'Slow down', 'yes', '2026-01-02', 'newsletter', '2026-05-06'),
  ('Q-5074', 'Pablo', 'pablo.garrido95@correo.example', 'Scent', 'yes', '2025-06-13', 'referral', ''),
  ('Q-5075', 'Elena', 'ELENA.SUAREZ@EXAMPLE.COM', 'Slow down', 'yes', '2024-08-06', 'tiktok', ''),
  ('Q-5076', 'Andrea', 'andrea.ruiz@example.com', 'Scent', 'yes', '2026-01-18', 'google', ''),
  ('Q-5077', 'Tomás', 'TOMAS.GARRIDO70@EXAMPLE.COM', 'Scent', 'no', '2024-06-12', 'newsletter', ''),
  ('Q-5078', 'Lucía', ' lucia.sanz16@example.org', 'Slow down', 'yes', '2025-08-07', 'referral', ''),
  ('Q-5079', 'Andrés', 'andres.moreno29@correo.example', 'Scent', 'yes', '2026-06-24', 'direct', ''),
  ('Q-5080', 'Lucía', 'LUCIA.SANCHEZ25@CORREO.EXAMPLE', 'Seal', 'yes', '2025-08-13', 'instagram', ''),
  ('Q-5081', 'María', ' maria.gomez@mail.example', 'Scent', 'no', '2026-01-10', 'tiktok', ''),
  ('Q-5082', 'Irene', 'irene.perez@example.org', 'Seal', 'yes', '2025-06-25', 'newsletter', ''),
  ('Q-5083', 'Íñigo', 'Inigo.gonzalez@mail.example', 'Scent', 'yes', '2025-06-15', 'google', ''),
  ('Q-5084', 'Tomás', 'Tomas.garcia@mail.example', 'Seal', 'yes', '2025-11-23', 'referral', '2026-09-13'),
  ('Q-5085', 'Claudia', 'Claudia.martin@example.org', 'Slow down', 'yes', '2025-06-16', 'direct', '2026-08-12'),
  ('Q-5086', 'Javier', ' javier.iglesias@correo.example', 'Slow down', 'no', '2026-06-03', 'referral', ''),
  ('Q-5087', 'Andrea', 'Andrea.dominguez78@correo.example', 'Scent', 'no', '2025-09-24', 'google', ''),
  ('Q-5088', 'Nerea', 'nerea.sanchez52@example.net', 'Seal', 'yes', '2024-08-16', 'newsletter', ''),
  ('Q-5089', 'Mario', 'mario.castillo@example.com ', 'Scent', 'no', '2025-08-02', 'direct', ''),
  ('Q-5090', 'Andrea', ' andrea.gil@correo.example', 'Unplug', 'no', '2024-04-02', 'google', ''),
  ('Q-5091', 'Gonzalo', 'GONZALO.FERNANDEZ@CORREO.EXAMPLE', 'Unplug', 'yes', '2026-02-20', 'direct', ''),
  ('Q-5092', 'Ainhoa', 'ainhoa.suarez10@correo.example', 'Slow down', 'yes', '2026-08-13', 'direct', ''),
  ('Q-5093', 'Silvia', 'silvia.serrano25@correo.example', 'Seal', 'no', '2024-05-20', 'instagram', ''),
  ('Q-5094', 'Claudia', 'claudia.hernandez@mail.example', 'Scent', 'yes', '2025-06-11', 'newsletter', ''),
  ('Q-5095', 'Irene', 'irene.fernandez@example.org ', 'Seal', 'no', '2026-06-21', 'referral', ''),
  ('Q-5096', 'Miriam', 'MIRIAM.GARRIDO@EXAMPLE.NET', 'Seal', 'yes', '2024-04-25', 'tiktok', ''),
  ('Q-5097', 'Patricia', 'PATRICIA.MENDEZ@MAIL.EXAMPLE', 'Slow down', 'yes', '2026-09-02', 'instagram', ''),
  ('Q-5098', 'Raquel', 'RAQUEL.SERRANO@EXAMPLE.NET', 'Unplug', 'yes', '2025-12-28', 'tiktok', ''),
  ('Q-5099', 'María', 'MARIA.RAMIREZ17@CORREO.EXAMPLE', 'Seal', 'yes', '2025-09-10', 'google', ''),
  ('Q-5100', 'Íñigo', 'inigo.santos@example.net', 'Seal', 'yes', '2025-06-01', 'google', ''),
  ('Q-5101', 'Ainhoa', 'AINHOA.BLANCO@MAIL.EXAMPLE', 'Unplug', 'yes', '2026-03-02', 'tiktok', ''),
  ('Q-5102', 'Óscar', 'oscar.castillo@example.net', 'Seal', 'yes', '2026-05-01', 'instagram', ''),
  ('Q-5103', 'Rubén', 'ruben.molina@example.org', 'Unplug', 'no', '2026-09-27', 'newsletter', ''),
  ('Q-5104', 'Sara', 'sara.rubio@example.org', 'Slow down', 'yes', '2024-07-21', 'google', ''),
  ('Q-5105', 'Ainhoa', 'ainhoa.fernandez@mail.example', 'Unplug', 'yes', '2026-04-09', 'referral', ''),
  ('Q-5106', 'María', 'maria.rodriguez@example.com', 'Scent', 'no', '2024-04-08', 'referral', ''),
  ('Q-5107', 'Sergio', 'sergio.gonzalez74@correo.example', 'Seal', 'yes', '2025-02-09', 'referral', ''),
  ('Q-5108', 'Óscar', 'oscar.iglesias@example.org ', 'Slow down', 'yes', '2024-10-12', 'google', ''),
  ('Q-5109', 'Cristina', 'CRISTINA.SANZ@EXAMPLE.ORG', 'Slow down', 'yes', '2024-08-08', 'tiktok', ''),
  ('Q-5110', 'Tomás', 'tomas.alonso17@example.net', 'Scent', 'yes', '2024-03-17', 'referral', ''),
  ('Q-5111', 'Nerea', 'nerea.ruiz@mail.example ', 'Seal', 'yes', '2025-11-18', 'direct', ''),
  ('Q-5112', 'Óscar', 'oscar.guerrero@correo.example', 'Scent', 'yes', '2026-05-04', 'google', ''),
  ('Q-5113', 'Nerea', 'nerea.blanco@mail.example ', 'Slow down', 'yes', '2025-11-19', 'direct', ''),
  ('Q-5114', 'Silvia', 'silvia.diaz@example.org', 'Unplug', 'no', '2024-12-23', 'instagram', ''),
  ('Q-5115', 'Iván', 'ivan.moreno@correo.example', 'Scent', 'yes', '2025-04-21', 'direct', ''),
  ('Q-5116', 'Alba', 'alba.morales@mail.example', 'Unplug', 'yes', '2025-12-10', 'referral', ''),
  ('Q-5117', 'Carmen', ' carmen.serrano@example.net', 'Scent', 'yes', '2026-02-03', 'instagram', ''),
  ('Q-5118', 'Silvia', 'silvia.castro@example.org', 'Scent', 'yes', '2024-11-27', 'direct', ''),
  ('Q-5119', 'Sergio', 'Sergio.munoz@mail.example', 'Slow down', 'yes', '2026-08-11', 'google', ''),
  ('Q-5120', 'Cristina', 'cristina.ramos@example.com', 'Unplug', 'yes', '2024-12-13', 'google', ''),
  ('Q-5121', 'Óscar', 'oscar.diaz@example.net', 'Scent', 'no', '2026-09-26', 'instagram', ''),
  ('Q-5122', 'Daniel', 'Daniel.mendez98@correo.example', 'Unplug', 'no', '2025-07-29', 'tiktok', ''),
  ('Q-5123', 'Iván', 'ivan.rubio@mail.example ', 'Unplug', 'yes', '2024-05-14', 'instagram', ''),
  ('Q-5124', 'Íñigo', 'inigo.cortes@example.com', 'Slow down', 'yes', '2025-06-30', 'direct', '2025-11-28'),
  ('Q-5125', 'Cristina', 'cristina.alonso@example.org', 'Scent', 'yes', '2025-06-11', 'instagram', ''),
  ('Q-5126', 'Marta', 'marta.gonzalez90@example.net', 'Slow down', 'no', '2025-02-13', 'referral', ''),
  ('Q-5127', 'Nerea', 'NEREA.FERNANDEZ@EXAMPLE.NET', 'Scent', 'yes', '2026-08-06', 'google', ''),
  ('Q-5128', 'Laura', 'laura.castillo@example.org', 'Scent', 'yes', '2024-12-19', 'tiktok', ''),
  ('Q-5129', 'Julia', 'julia.mendez18@mail.example', 'Scent', 'yes', '2026-05-01', 'newsletter', ''),
  ('Q-5130', 'Rubén', 'ruben.navarro@mail.example', 'Seal', 'yes', '2024-03-05', 'instagram', ''),
  ('Q-5131', 'Natalia', 'NATALIA.MOLINA@EXAMPLE.NET', 'Unplug', 'yes', '2024-08-12', 'direct', ''),
  ('Q-5132', 'Patricia', 'patricia.vazquez99@example.org', 'Seal', 'yes', '2024-09-27', 'instagram', ''),
  ('Q-5133', 'Elena', 'elena.moreno@example.net ', 'Seal', 'yes', '2025-04-01', 'referral', ''),
  ('Q-5134', 'Íñigo', 'INIGO.CASTRO@EXAMPLE.COM', 'Slow down', 'yes', '2024-03-13', 'instagram', ''),
  ('Q-5135', 'Noelia', 'noelia.sanchez@correo.example', 'Seal', 'yes', '2025-05-02', 'newsletter', ''),
  ('Q-5136', 'Ainhoa', ' ainhoa.rubio@example.net', 'Scent', 'yes', '2024-05-17', 'instagram', '2026-09-09'),
  ('Q-5137', 'Laura', 'laura.munoz@example.com', 'Slow down', 'no', '2026-05-22', 'referral', ''),
  ('Q-5138', 'Jorge', 'jorge.martin@example.net ', 'Scent', 'yes', '2026-04-16', 'newsletter', ''),
  ('Q-5139', 'Javier', 'JAVIER.BLANCO@EXAMPLE.COM', 'Unplug', 'yes', '2026-08-11', 'tiktok', ''),
  ('Q-5140', 'Hugo', 'hugo.jimenez@example.org', 'Slow down', 'yes', '2026-04-15', 'direct', ''),
  ('Q-5141', 'Hugo', ' hugo.nunez@example.org', 'Unplug', 'yes', '2026-09-25', 'google', '2026-12-02'),
  ('Q-5142', 'Claudia', 'claudia.gil@mail.example', 'Slow down', 'yes', '2026-01-16', 'referral', ''),
  ('Q-5143', 'Marta', 'MARTA.TORRES@CORREO.EXAMPLE', 'Slow down', 'yes', '2024-11-20', 'tiktok', ''),
  ('Q-5144', 'Nerea', 'Nerea.guerrero@example.com', 'Scent', 'no', '2024-07-14', 'newsletter', ''),
  ('Q-5145', 'Beatriz', 'Beatriz.gonzalez@example.com', 'Unplug', 'no', '2026-04-03', 'direct', ''),
  ('Q-5146', 'Gonzalo', 'Gonzalo.suarez67@mail.example', 'Slow down', 'yes', '2024-07-03', 'instagram', ''),
  ('Q-5147', 'Iván', 'ivan.blanco@correo.example', 'Slow down', 'yes', '2024-10-25', 'referral', ''),
  ('Q-5148', 'Alba', 'alba.molina@mail.example', 'Seal', 'no', '2025-11-07', 'google', ''),
  ('Q-5149', 'Victoria', 'VICTORIA.ALONSO26@EXAMPLE.NET', 'Slow down', 'no', '2026-06-04', 'direct', ''),
  ('Q-5150', 'Rubén', 'Ruben.vazquez@correo.example', 'Seal', 'yes', '2024-09-26', 'referral', ''),
  ('Q-5151', 'Silvia', 'SILVIA.MENDEZ@CORREO.EXAMPLE', 'Seal', 'no', '2026-04-17', 'google', ''),
  ('Q-5152', 'Julia', 'JULIA.MARTINEZ@EXAMPLE.COM', 'Seal', 'yes', '2025-06-01', 'instagram', ''),
  ('Q-5153', 'Irene', 'IRENE.DELGADO1@MAIL.EXAMPLE', 'Seal', 'no', '2024-06-29', 'direct', ''),
  ('Q-5154', 'Andrea', 'Andrea.medina@example.com', 'Unplug', 'yes', '2025-02-05', 'tiktok', ''),
  ('Q-5155', 'Ainhoa', 'ainhoa.alonso@correo.example ', 'Scent', 'yes', '2024-05-18', 'google', ''),
  ('Q-5156', 'Miriam', 'Miriam.cortes@example.com', 'Unplug', 'yes', '2025-04-24', 'tiktok', ''),
  ('Q-5157', 'Rocío', 'rocio.hernandez@example.com', 'Slow down', 'yes', '2026-11-23', 'referral', ''),
  ('Q-5158', 'Marta', 'MARTA.LOZANO@EXAMPLE.COM', 'Seal', 'yes', '2024-10-21', 'tiktok', ''),
  ('Q-5159', 'Raquel', 'raquel.ortega@correo.example', 'Slow down', 'yes', '2025-06-15', 'instagram', ''),
  ('Q-5160', 'Adrián', 'ADRIAN.RUBIO@EXAMPLE.COM', 'Scent', 'no', '2026-03-12', 'referral', ''),
  ('Q-5161', 'María', 'Maria.moreno@example.org', 'Scent', 'yes', '2026-03-31', 'tiktok', ''),
  ('Q-5162', 'Rubén', 'ruben.suarez@example.net', 'Scent', 'yes', '2024-03-15', 'direct', ''),
  ('Q-5163', 'Paula', 'PAULA.MARTINEZ49@EXAMPLE.COM', 'Slow down', 'no', '2025-09-20', 'newsletter', ''),
  ('Q-5164', 'Ainhoa', 'ainhoa.iglesias24@correo.example ', 'Scent', 'yes', '2024-12-04', 'tiktok', ''),
  ('Q-5165', 'Inés', 'ines.alonso@mail.example', 'Seal', 'yes', '2025-11-22', 'instagram', ''),
  ('Q-5166', 'Sara', 'sara.prieto@correo.example', 'Slow down', 'yes', '2026-03-28', 'newsletter', ''),
  ('Q-5167', 'Javier', 'javier.fernandez@example.com', 'Seal', 'yes', '2025-10-06', 'newsletter', ''),
  ('Q-5168', 'Íñigo', ' inigo.cano@example.net', 'Unplug', 'yes', '2026-02-15', 'newsletter', ''),
  ('Q-5169', 'Elena', 'elena.guerrero@example.org', 'Unplug', 'yes', '2025-03-04', 'tiktok', ''),
  ('Q-5170', 'Rocío', 'ROCIO.JIMENEZ@MAIL.EXAMPLE', 'Unplug', 'yes', '2026-04-20', 'google', ''),
  ('Q-5171', 'Jorge', 'jorge.santos@example.net', 'Slow down', 'yes', '2026-11-15', 'instagram', '2026-12-10'),
  ('Q-5172', 'Ainhoa', 'AINHOA.SANTOS@CORREO.EXAMPLE', 'Unplug', 'no', '2025-03-26', 'google', ''),
  ('Q-5173', 'Lucía', 'LUCIA.SUAREZ@CORREO.EXAMPLE', 'Unplug', 'yes', '2025-07-21', 'referral', '2026-01-27'),
  ('Q-5174', 'Irene', 'irene.prieto38@example.net', 'Slow down', 'yes', '2025-08-09', 'google', ''),
  ('Q-5175', 'Natalia', 'natalia.gomez@example.com', 'Slow down', 'yes', '2026-11-15', 'newsletter', ''),
  ('Q-5176', 'Javier', 'javier.gutierrez90@example.org ', 'Seal', 'yes', '2024-05-07', 'tiktok', ''),
  ('Q-5177', 'Daniel', 'daniel.garcia@correo.example', 'Seal', 'yes', '2024-07-31', 'direct', ''),
  ('Q-5178', 'Andrés', 'andres.rubio@example.org', 'Seal', 'yes', '2025-10-30', 'google', ''),
  ('Q-5179', 'Adrián', ' adrian.ruiz@example.com', 'Slow down', 'no', '2026-02-03', 'tiktok', ''),
  ('Q-5180', 'Raquel', 'raquel.nunez@correo.example', 'Unplug', 'no', '2024-05-12', 'referral', ''),
  ('Q-5181', 'Iván', 'ivan.dominguez@example.org', 'Unplug', 'yes', '2026-03-11', 'instagram', ''),
  ('Q-5182', 'Beatriz', 'beatriz.gomez27@mail.example ', 'Slow down', 'yes', '2025-06-12', 'google', ''),
  ('Q-5183', 'Adrián', 'adrian.sanz@example.com', 'Unplug', 'yes', '2024-11-15', 'referral', ''),
  ('Q-5184', 'Pablo', 'pablo.gutierrez@example.net', 'Unplug', 'yes', '2025-12-27', 'referral', ''),
  ('Q-5185', 'Julia', 'JULIA.GONZALEZ90@EXAMPLE.COM', 'Slow down', 'no', '2025-12-31', 'direct', ''),
  ('Q-5186', 'Noelia', 'NOELIA.GARCIA@EXAMPLE.NET', 'Slow down', 'yes', '2026-03-19', 'direct', ''),
  ('Q-5187', 'Julia', 'Julia.nunez@example.com', 'Unplug', 'yes', '2026-05-25', 'tiktok', ''),
  ('Q-5188', 'Óscar', 'oscar.gomez8@mail.example', 'Seal', 'no', '2026-03-22', 'tiktok', ''),
  ('Q-5189', 'Elena', 'elena.iglesias@example.org', 'Slow down', 'yes', '2025-01-18', 'tiktok', ''),
  ('Q-5190', 'Raquel', 'raquel.suarez@example.org', 'Seal', 'yes', '2025-06-24', 'direct', ''),
  ('Q-5191', 'Jorge', 'jorge.ortega91@correo.example', 'Scent', 'no', '2025-06-25', 'tiktok', ''),
  ('Q-5192', 'Pablo', 'pablo.navarro@example.net', 'Scent', 'yes', '2025-10-11', 'instagram', ''),
  ('Q-5193', 'Paula', 'PAULA.HERNANDEZ88@MAIL.EXAMPLE', 'Slow down', 'no', '2024-09-01', 'direct', ''),
  ('Q-5194', 'Paula', ' paula.lozano@correo.example', 'Slow down', 'yes', '2025-11-09', 'referral', '2026-10-29'),
  ('Q-5195', 'Mario', 'mario.fernandez@mail.example', 'Unplug', 'yes', '2025-01-18', 'direct', ''),
  ('Q-5196', 'Carmen', 'carmen.martinez62@example.net ', 'Slow down', 'yes', '2024-03-16', 'referral', ''),
  ('Q-5197', 'Blanca', 'blanca.rodriguez38@example.org', 'Seal', 'no', '2024-05-02', 'referral', ''),
  ('Q-5198', 'Raquel', 'raquel.rodriguez@example.com', 'Slow down', 'no', '2024-12-05', 'instagram', ''),
  ('Q-5199', 'Nerea', 'nerea.martin@mail.example', 'Scent', 'no', '2026-04-01', 'instagram', ''),
  ('Q-5200', 'Blanca', 'BLANCA.GUTIERREZ@CORREO.EXAMPLE', 'Unplug', 'yes', '2026-09-18', 'tiktok', ''),
  ('Q-5201', 'Tomás', 'tomas.ortiz@correo.example', 'Slow down', 'no', '2025-10-20', 'instagram', ''),
  ('Q-5202', 'Íñigo', 'inigo.hernandez45@mail.example', 'Scent', 'yes', '2024-06-13', 'newsletter', ''),
  ('Q-5203', 'Hugo', 'hugo.vazquez@example.org', 'Slow down', 'yes', '2025-01-24', 'google', ''),
  ('Q-5204', 'Hugo', 'Hugo.delgado@correo.example', 'Unplug', 'yes', '2024-04-15', 'referral', ''),
  ('Q-5205', 'Claudia', 'claudia.dominguez@example.net', 'Seal', 'no', '2026-08-12', 'newsletter', ''),
  ('Q-5206', 'Sara', 'sara.hernandez@example.org', 'Scent', 'yes', '2024-09-27', 'tiktok', ''),
  ('Q-5207', 'Elena', 'elena.castillo@example.com', 'Slow down', 'yes', '2024-11-22', 'instagram', ''),
  ('Q-5208', 'María', 'maria.vazquez@example.org ', 'Scent', 'no', '2026-04-19', 'direct', ''),
  ('Q-5209', 'Javier', 'javier.castro@mail.example ', 'Unplug', 'yes', '2026-09-26', 'newsletter', ''),
  ('Q-5210', 'Inés', 'Ines.hernandez@mail.example', 'Seal', 'yes', '2026-08-20', 'newsletter', ''),
  ('Q-5211', 'Sara', 'sara.navarro5@example.net', 'Unplug', 'yes', '2026-04-16', 'referral', ''),
  ('Q-5212', 'Elena', 'elena.ramos@example.org', 'Scent', 'yes', '2024-07-16', 'newsletter', ''),
  ('Q-5213', 'Nerea', 'Nerea.rubio77@correo.example', 'Scent', 'yes', '2024-07-27', 'referral', ''),
  ('Q-5214', 'Mario', 'mario.cano@correo.example', 'Unplug', 'no', '2024-08-06', 'newsletter', ''),
  ('Q-5215', 'María', 'maria.marin@example.org', 'Seal', 'yes', '2024-05-04', 'direct', ''),
  ('Q-5216', 'Alba', 'alba.ramirez35@example.com', 'Unplug', 'yes', '2025-04-28', 'google', ''),
  ('Q-5217', 'Irene', 'irene.sanz@example.com ', 'Slow down', 'no', '2025-07-20', 'instagram', ''),
  ('Q-5218', 'Íñigo', 'INIGO.GIL@EXAMPLE.COM', 'Unplug', 'yes', '2024-06-07', 'tiktok', '2025-01-26'),
  ('Q-5219', 'Daniel', 'daniel.garrido@correo.example', 'Unplug', 'yes', '2026-03-08', 'google', ''),
  ('Q-5220', 'Nerea', 'nerea.romero@example.net ', 'Unplug', 'yes', '2026-10-29', 'google', ''),
  ('Q-5221', 'Hugo', 'hugo.rodriguez@example.com', 'Slow down', 'yes', '2026-01-06', 'google', ''),
  ('Q-5222', 'Rubén', 'ruben.serrano@example.net', 'Scent', 'yes', '2024-03-01', 'direct', ''),
  ('Q-5223', 'Pablo', 'pablo.jimenez@example.com', 'Slow down', 'no', '2025-09-15', 'instagram', ''),
  ('Q-5224', 'Rubén', 'RUBEN.SANTOS@EXAMPLE.NET', 'Unplug', 'yes', '2024-12-05', 'newsletter', ''),
  ('Q-5225', 'Paula', 'paula.sanchez@example.com', 'Seal', 'no', '2026-09-18', 'tiktok', ''),
  ('Q-5226', 'Gonzalo', ' gonzalo.jimenez@example.net', 'Scent', 'yes', '2024-10-27', 'google', ''),
  ('Q-5227', 'Natalia', 'Natalia.gil@example.com', 'Scent', 'no', '2025-01-26', 'tiktok', ''),
  ('Q-5228', 'Marta', ' marta.gomez@example.net', 'Slow down', 'yes', '2026-05-14', 'google', ''),
  ('Q-5229', 'Iván', 'ivan.castillo92@mail.example ', 'Seal', 'no', '2024-03-12', 'newsletter', ''),
  ('Q-5230', 'Íñigo', 'INIGO.PEREZ@EXAMPLE.ORG', 'Slow down', 'no', '2026-07-18', 'referral', ''),
  ('Q-5231', 'Gonzalo', 'gonzalo.gil@example.net ', 'Slow down', 'yes', '2025-07-01', 'tiktok', ''),
  ('Q-5232', 'Pablo', ' pablo.marin@correo.example', 'Seal', 'yes', '2025-08-07', 'instagram', ''),
  ('Q-5233', 'Miriam', 'Miriam.vazquez@mail.example', 'Seal', 'yes', '2024-07-29', 'tiktok', ''),
  ('Q-5234', 'Mario', 'mario.perez6@example.net', 'Seal', 'yes', '2024-05-14', 'tiktok', ''),
  ('Q-5235', 'Nerea', 'Nerea.dominguez@mail.example', 'Slow down', 'no', '2025-01-31', 'referral', ''),
  ('Q-5236', 'Beatriz', 'beatriz.diaz69@mail.example', 'Slow down', 'yes', '2026-02-06', 'newsletter', '2026-10-25'),
  ('Q-5237', 'Marta', 'Marta.sanchez@mail.example', 'Slow down', 'no', '2024-08-09', 'instagram', ''),
  ('Q-5238', 'Alba', 'alba.moreno@example.com ', 'Slow down', 'yes', '2026-05-23', 'tiktok', ''),
  ('Q-5239', 'Andrea', 'andrea.iglesias@mail.example', 'Scent', 'yes', '2025-08-25', 'instagram', ''),
  ('Q-5240', 'Javier', ' javier.diaz@mail.example', 'Seal', 'no', '2026-10-17', 'tiktok', ''),
  ('Q-5241', 'Rubén', 'Ruben.gonzalez@correo.example', 'Unplug', 'yes', '2026-04-12', 'direct', ''),
  ('Q-5242', 'Rubén', 'RUBEN.JIMENEZ@MAIL.EXAMPLE', 'Scent', 'yes', '2026-09-20', 'referral', ''),
  ('Q-5243', 'Sara', 'Sara.gil@mail.example', 'Slow down', 'yes', '2025-09-07', 'tiktok', '2025-12-16'),
  ('Q-5244', 'Natalia', 'natalia.santos@example.net ', 'Slow down', 'no', '2025-05-27', 'direct', ''),
  ('Q-5245', 'Sara', 'sara.ramirez@example.net ', 'Scent', 'yes', '2026-06-12', 'referral', ''),
  ('Q-5246', 'Marta', 'MARTA.LOPEZ@CORREO.EXAMPLE', 'Slow down', 'yes', '2026-07-04', 'tiktok', ''),
  ('Q-5247', 'Patricia', 'Patricia.garrido@example.org', 'Scent', 'no', '2024-09-09', 'tiktok', ''),
  ('Q-5248', 'Raquel', 'raquel.alvarez@example.com', 'Slow down', 'no', '2024-03-11', 'newsletter', ''),
  ('Q-5249', 'Paula', 'paula.diaz@correo.example', 'Seal', 'yes', '2026-05-22', 'tiktok', ''),
  ('Q-5250', 'Claudia', 'claudia.cruz@mail.example', 'Unplug', 'yes', '2024-12-26', 'instagram', ''),
  ('Q-5251', 'Pablo', 'pablo.diaz21@example.com', 'Slow down', 'no', '2026-08-22', 'newsletter', ''),
  ('Q-5252', 'Elena', 'elena.molina94@example.org', 'Unplug', 'yes', '2024-10-16', 'tiktok', '2025-08-31'),
  ('Q-5253', 'Íñigo', 'inigo.moreno@correo.example', 'Unplug', 'yes', '2025-02-12', 'instagram', ''),
  ('Q-5254', 'Patricia', ' patricia.suarez20@mail.example', 'Unplug', 'no', '2026-10-14', 'direct', ''),
  ('Q-5255', 'María', 'maria.cruz@example.com ', 'Seal', 'yes', '2026-06-26', 'newsletter', '2026-07-18'),
  ('Q-5256', 'Pablo', ' pablo.alonso@example.net', 'Unplug', 'yes', '2025-06-22', 'google', ''),
  ('Q-5257', 'Sara', 'sara.suarez@example.com', 'Seal', 'yes', '2025-02-19', 'instagram', ''),
  ('Q-5258', 'Gonzalo', 'gonzalo.morales@mail.example', 'Scent', 'no', '2025-04-20', 'instagram', ''),
  ('Q-5259', 'Sara', 'SARA.DIAZ@EXAMPLE.COM', 'Unplug', 'yes', '2026-08-12', 'tiktok', ''),
  ('Q-5260', 'Andrea', 'andrea.morales@mail.example', 'Seal', 'no', '2026-11-28', 'referral', ''),
  ('Q-5261', 'Adrián', ' adrian.castillo@mail.example', 'Seal', 'no', '2024-12-16', 'google', ''),
  ('Q-5262', 'Jorge', ' jorge.ruiz@example.org', 'Slow down', 'no', '2026-02-18', 'newsletter', ''),
  ('Q-5263', 'Sofía', ' sofia.gil@example.net', 'Seal', 'no', '2026-06-24', 'direct', ''),
  ('Q-5264', 'Sofía', 'sofia.santos35@example.com', 'Slow down', 'yes', '2025-11-23', 'tiktok', ''),
  ('Q-5265', 'Sofía', 'sofia.sanz@example.net ', 'Slow down', 'yes', '2024-07-04', 'direct', ''),
  ('Q-5266', 'Tomás', ' tomas.vazquez@example.com', 'Seal', 'yes', '2024-08-16', 'tiktok', ''),
  ('Q-5267', 'Lucía', 'lucia.guerrero27@mail.example', 'Scent', 'yes', '2024-09-20', 'tiktok', ''),
  ('Q-5268', 'Diego', 'diego.nunez@example.net', 'Slow down', 'yes', '2025-01-01', 'google', ''),
  ('Q-5269', 'Claudia', ' claudia.ortiz@example.net', 'Unplug', 'yes', '2026-07-22', 'newsletter', ''),
  ('Q-5270', 'Iván', 'IVAN.RUIZ@CORREO.EXAMPLE', 'Slow down', 'yes', '2025-03-18', 'direct', ''),
  ('Q-5271', 'Blanca', 'Blanca.alvarez@example.com', 'Slow down', 'yes', '2024-12-23', 'tiktok', ''),
  ('Q-5272', 'Tomás', ' tomas.torres@mail.example', 'Slow down', 'yes', '2025-06-16', 'instagram', ''),
  ('Q-5273', 'Tomás', 'tomas.castillo@example.com', 'Unplug', 'yes', '2026-08-25', 'referral', ''),
  ('Q-5274', 'Alba', 'alba.santos84@example.net', 'Scent', 'yes', '2024-04-15', 'newsletter', ''),
  ('Q-5275', 'Álvaro', 'alvaro.diaz@correo.example', 'Scent', 'no', '2025-10-16', 'direct', ''),
  ('Q-5276', 'Mario', 'sara.prieto@correo.example', 'Scent', 'yes', '2026-09-04', 'referral', ''),
  ('Q-5277', 'Paula', 'ruben.suarez@example.net', 'Seal', 'yes', '2025-07-18', 'referral', ''),
  ('Q-5278', 'Silvia', 'marta.sanchez@mail.example', 'Slow down', 'yes', '2025-05-11', 'referral', ''),
  ('Q-5279', 'Ainhoa', 'paula.martinez49@example.com', 'Scent', 'yes', '2025-12-15', 'referral', ''),
  ('Q-5280', 'Alba', 'natalia.gomez@example.com', 'Scent', 'yes', '2026-03-13', 'referral', '')
) v(signup_id, first_name, email, quiz_result, newsletter_optin, signed_up_on, utm_source, unsubscribed_on)
where not exists (select 1 from src_quiz_signups);

insert into src_popup_tickets (ticket_id, customer_name, mobile, sold_at, market, product, amount_eur, stamp_card)
select * from (values
  ('T-730', 'Rocío Iglesias', '718 181 581', '04/07/2026', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, 'QC-8360'),
  ('T-731', 'Álvaro Morales', '+34 624 47 79 66', '16/07/2026', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-704', 'pablo vázquez', '737-748-355', '06/12/2025', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-800', '780 604 607', '', '13/11/2026', 'Mercado de San Fernando', 'Unplug Shower Oil 200 ml', 19.00, 'QC-8341'),
  ('T-791', 'álvaro rodríguez', '702677852', '21/04/2026', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-878', 'Tomas Torres', '734-867-855', '30/10/2026', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-735', 'Gonzalo Martín', '732-925-500', '23/04/2025', 'Pop-up Malasaña', 'Off-Switch Mist 50 ml', 16.00, 'QC-6023'),
  ('T-755', 'PAULA SERRANO', '799 044 287', '18/08/2025', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-802', 'Daniel Prieto', '705-405-327', '21/05/2026', 'Mercado de Motores', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-841', 'Natalia Santos', '794 754 485', '05/04/2026', 'Mercado de Motores', 'Ritual Kit', 69.00, ''),
  ('T-835', 'Javier Díaz', '+34 768 50 78 08', '18/09/2026', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, 'QC-1726'),
  ('T-776', 'Elena Ramírez', '646-301-068', '14/09/2026', 'Mercado de Motores', 'Slow Body Oil 100 ml', 34.00, 'QC-1696'),
  ('T-737', 'LUCÍA LOZANO', '609004864', '08/03/2026', 'Mercado de San Fernando', 'Ritual Kit', 69.00, ''),
  ('T-707', 'Andrés Lozano', '648457974', '19/12/2025', 'Pop-up Malasaña', 'Ritual Kit', 69.00, 'QC-1853'),
  ('T-815', '616 604 197', '', '27/09/2026', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, 'QC-3933'),
  ('T-789', '+34 790 12 09 27', '', '27/03/2026', 'Mercado de Motores', 'Night Balm 50 ml', 28.00, 'QC-1316'),
  ('T-783', 'ÁLVARO GARRIDO', '630272378', '03/08/2026', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-869', 'Sofía Sanz', '+34 777 22 51 11', '31/07/2026', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, 'QC-3496'),
  ('T-876', 'Iván Ruiz', '+34 749 57 27 49', '31/05/2026', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, 'QC-8915'),
  ('T-840', '794 754 485', '', '26/09/2026', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-738', 'Rubén  Castro', '744-634-048', '23/07/2026', 'Mercado de San Fernando', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-746', '683004253', '', '29/05/2026', 'Pop-up Malasaña', 'Off-Switch Mist 50 ml', 16.00, 'QC-2341'),
  ('T-715', 'Sara Serrano', '663498813', '28/07/2026', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, 'QC-8637'),
  ('T-781', 'Cristina Ruiz', '779 399 312', '17/06/2025', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, ''),
  ('T-872', 'Lucía Guerrero', '+34 696 66 76 79', '07/10/2026', 'Mercado de Motores', 'Ritual Kit', 69.00, 'QC-9841'),
  ('T-830', 'Marta Sanchez', '786 753 222', '27/06/2025', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, 'QC-5013'),
  ('T-839', 'Sara Gil', '+34 727 27 38 70', '02/11/2025', 'Mercado de San Fernando', 'Night Balm 50 ml', 28.00, 'QC-1955'),
  ('T-786', 'Iván Jiménez', '+34 797 97 71 65', '13/10/2026', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, 'QC-5746'),
  ('T-778', 'Miriam Ortiz', '711 329 657', '25/09/2025', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, 'QC-3145'),
  ('T-753', 'Daniel Núñez', '781-205-696', '21/05/2026', 'Mercado de San Fernando', 'Off-Switch Mist 50 ml', 16.00, 'QC-1290'),
  ('T-705', 'Javier  Moreno', '730 648 472', '29/04/2026', 'Mercado de Motores', 'Unplug Shower Oil 200 ml', 19.00, 'QC-2853'),
  ('T-809', 'Ainhoa Lozano', '+34 678 11 28 38', '22/06/2026', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-806', 'Irene Guerrero', '794 655 204', '04/06/2026', 'Feria Navideña Matadero', 'Ritual Kit', 69.00, 'QC-6922'),
  ('T-825', 'Pablo Marín', '712 960 942', '31/01/2026', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-729', 'lucía rodríguez', '728183719', '04/05/2025', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-796', 'Raquel Méndez', '768-512-500', '07/06/2025', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, 'QC-3429'),
  ('T-759', 'Silvia Iglesias', '631672888', '21/05/2026', 'Mercado de Motores', 'Off-Switch Mist 50 ml', 16.00, ''),
  ('T-771', 'Tomás Cano', '770-869-764', '04/10/2025', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-712', 'Pablo Sanz', '672-496-030', '24/11/2026', 'Mercado de San Fernando', 'Ritual Kit', 69.00, ''),
  ('T-853', 'María Cruz', '692 240 779', '10/02/2026', 'Mercado de Motores', 'Off-Switch Mist 50 ml', 16.00, 'QC-7638'),
  ('T-814', 'Raquel Santos', '735-536-618', '30/03/2025', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, 'QC-6727'),
  ('T-889', 'María Serrano', '+34 779 70 16 00', '29/07/2026', 'Pop-up Malasaña', 'Night Balm 50 ml', 28.00, ''),
  ('T-756', 'Paula Serrano', '799 044 287', '22/05/2025', 'Mercado de Motores', 'Off-Switch Mist 50 ml', 16.00, ''),
  ('T-813', 'Natalia Pérez', '731579265', '20/11/2025', 'Pop-up Malasaña', 'Off-Switch Mist 50 ml', 16.00, 'QC-3350'),
  ('T-737', 'LUCÍA LOZANO', '609004864', '08/03/2026', 'Mercado de San Fernando', 'Ritual Kit', 69.00, ''),
  ('T-788', 'Lucía Moreno', '+34 790 12 09 27', '11/04/2026', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, 'QC-1316'),
  ('T-867', 'Sofía  Sanz', '+34 777 22 51 11', '26/09/2026', 'Mercado de Motores', 'Night Balm 50 ml', 28.00, 'QC-3496'),
  ('T-881', 'Tomás Castillo', '630 015 684', '14/08/2025', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-710', 'Tomás Gutiérrez', '749-190-498', '01/10/2025', 'Mercado de San Fernando', 'Unplug Shower Oil 200 ml', 19.00, 'QC-9267'),
  ('T-724', 'Jorge Díaz', '+34 657 63 66 50', '09/04/2026', 'Pop-up Malasaña', 'Ritual Kit', 69.00, 'QC-5893'),
  ('T-856', 'Pablo Alonso', '795574986', '30/06/2025', 'Mercado de Motores', 'Night Balm 50 ml', 28.00, 'QC-3022'),
  ('T-760', 'DANIEL IGLESIAS', '756692737', '13/08/2026', 'Mercado de Motores', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-827', 'Mario Pérez', '+34 612 46 93 15', '06/02/2026', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-831', 'Marta Sánchez', '786 753 222', '29/06/2025', 'Pop-up Malasaña', 'Night Balm 50 ml', 28.00, 'QC-5013'),
  ('T-885', 'álvaro díaz', '+34 627 20 98 30', '18/05/2026', 'Mercado de San Fernando', 'Night Balm 50 ml', 28.00, 'QC-5173'),
  ('T-723', 'Jorge Díaz', '+34 657 63 66 50', '08/09/2026', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, 'QC-5893'),
  ('T-728', 'Rubén Ramos', '779-155-720', '18/03/2026', 'Pop-up Malasaña', 'Ritual Kit', 69.00, ''),
  ('T-804', 'Gonzalo Díaz', '648 708 950', '14/07/2026', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, 'QC-5156'),
  ('T-886', 'Mario Díaz', '612588947', '30/12/2025', 'Mercado de Motores', 'Night Balm 50 ml', 28.00, ''),
  ('T-779', 'Irene Cano', '631 545 775', '28/09/2026', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, 'QC-2538'),
  ('T-870', 'Tomas Vazquez', '786-774-704', '10/04/2025', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-754', 'Daniel Núñez', '781-205-696', '07/11/2025', 'Mercado de Motores', 'Ritual Kit', 69.00, 'QC-1290'),
  ('T-858', 'Sara Suárez', '797349320', '19/02/2026', 'Mercado de Motores', 'Night Balm 50 ml', 28.00, ''),
  ('T-719', 'BEATRIZ CANO', '+34 644 89 59 91', '31/03/2026', 'Mercado de Motores', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-837', 'Rubén Jiménez', '+34 639 59 79 65', '05/07/2025', 'Mercado de Motores', 'Slow Body Oil 100 ml', 34.00, 'QC-9837'),
  ('T-763', 'María Molina', '696-794-563', '11/08/2025', 'Mercado de San Fernando', 'Night Balm 50 ml', 28.00, ''),
  ('T-819', 'Natalia Gil', '661389334', '18/04/2026', 'Mercado de Motores', 'Night Balm 50 ml', 28.00, 'QC-8290'),
  ('T-795', 'Raquel Méndez', '768-512-500', '02/08/2025', 'Mercado de Motores', 'Slow Body Oil 100 ml', 34.00, 'QC-3429'),
  ('T-866', 'Sofía Santos', '797042452', '22/04/2026', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, 'QC-4086'),
  ('T-842', 'Natalia Santos', '794 754 485', '12/10/2025', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, ''),
  ('T-829', 'Beatriz  Díaz', '776 903 439', '26/02/2026', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-780', 'Cristina Ruiz', '779 399 312', '21/02/2026', 'Mercado de San Fernando', 'Night Balm 50 ml', 28.00, ''),
  ('T-732', 'Hugo Martínez', '+34 697 20 10 39', '29/06/2026', 'Mercado de San Fernando', 'Unplug Shower Oil 200 ml', 19.00, 'QC-5663'),
  ('T-702', 'Andrea Méndez', '743567123', '06/02/2026', 'Mercado de San Fernando', 'Unplug Shower Oil 200 ml', 19.00, 'QC-9074'),
  ('T-758', 'Paula  Méndez', '720 978 713', '08/05/2025', 'Mercado de San Fernando', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-733', 'Hugo Martinez', '+34 697 20 10 39', '06/07/2026', 'Mercado de San Fernando', 'Night Balm 50 ml', 28.00, 'QC-5663'),
  ('T-857', 'Sara Suárez', '797349320', '06/12/2026', 'Mercado de San Fernando', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-777', 'Miriam Ortiz', '711 329 657', '24/10/2026', 'Feria Navideña Matadero', 'Ritual Kit', 69.00, 'QC-3145'),
  ('T-824', 'Pablo Marín', '712 960 942', '13/08/2026', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-743', 'Ainhoa Ramirez', '+34 612 92 44 51', '17/05/2026', 'Pop-up Malasaña', 'Ritual Kit', 69.00, 'QC-7070'),
  ('T-874', 'Claudia Ortiz', '617 247 838', '21/09/2026', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-873', 'Diego Núñez', '773-992-283', '31/10/2026', 'Mercado de San Fernando', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-725', 'Irene Alonso', '766440561', '08/04/2025', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, 'QC-6167'),
  ('T-875', 'Iván Ruiz', '+34 749 57 27 49', '04/04/2025', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, 'QC-8915'),
  ('T-818', 'Gonzalo Jiménez', '+34 774 31 84 77', '03/12/2025', 'Mercado de Motores', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-766', 'Óscar  Prieto', '756224607', '28/04/2026', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-811', 'ÓSCAR MORENO', '673-521-051', '15/05/2026', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, 'QC-8368'),
  ('T-855', 'MARÍA CRUZ', '692 240 779', '26/03/2025', 'Pop-up Malasaña', 'Off-Switch Mist 50 ml', 16.00, 'QC-7638'),
  ('T-807', 'Pablo Muñoz', '+34 652 05 96 96', '27/06/2026', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-799', 'Inés Prieto', '780 604 607', '30/04/2025', 'Pop-up Malasaña', 'Ritual Kit', 69.00, 'QC-8341'),
  ('T-833', 'ANDREA IGLESIAS', '657-746-688', '09/10/2026', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-816', 'Marcos Marin', '684 660 103', '16/12/2025', 'Pop-up Malasaña', 'Off-Switch Mist 50 ml', 16.00, ''),
  ('T-773', 'carmen gutiérrez', '778309238', '07/04/2026', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-736', 'Adrián Martín', '+34 752 91 51 89', '23/05/2026', 'Mercado de San Fernando', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-701', 'Andrea  Méndez', '743567123', '12/01/2026', 'Mercado de Motores', 'Ritual Kit', 69.00, 'QC-9074'),
  ('T-752', '+34 784 13 40 83', '', '13/08/2026', 'Mercado de San Fernando', 'Night Balm 50 ml', 28.00, ''),
  ('T-793', 'ANDRÉS MARÍN', '+34 679 69 23 61', '16/02/2026', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-722', 'Andrea Ortega', '+34 734 41 68 28', '06/01/2026', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, 'QC-7013'),
  ('T-749', 'Tomás Ortega', '733 155 431', '20/06/2025', 'Mercado de San Fernando', 'Night Balm 50 ml', 28.00, 'QC-4306'),
  ('T-821', 'Iván Castillo', '610 074 400', '04/08/2025', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, 'QC-3626'),
  ('T-884', 'Álvaro Díaz', '+34 627 20 98 30', '26/12/2025', 'Mercado de Motores', 'Unplug Shower Oil 200 ml', 19.00, 'QC-5173'),
  ('T-847', 'Paula Díaz', '704438491', '02/03/2025', 'Pop-up Malasaña', 'Night Balm 50 ml', 28.00, 'QC-3025'),
  ('T-741', 'Alba  Martínez', '613-498-056', '26/05/2025', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, ''),
  ('T-886', 'Mario Díaz', '612588947', '30/12/2025', 'Mercado de Motores', 'Night Balm 50 ml', 28.00, ''),
  ('T-713', 'Sara Ramos', '650946798', '26/09/2026', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-805', 'Gonzalo Díaz', '648 708 950', '12/07/2026', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, 'QC-5156'),
  ('T-826', 'Miriam Vázquez', '+34 760 83 19 07', '20/03/2025', 'Feria Navideña Matadero', 'Off-Switch Mist 50 ml', 16.00, ''),
  ('T-848', 'CLAUDIA CRUZ', '630884246', '16/06/2025', 'Mercado de San Fernando', 'Off-Switch Mist 50 ml', 16.00, 'QC-3176'),
  ('T-801', 'Inés Prieto', '780 604 607', '28/04/2026', 'Mercado de Motores', 'Ritual Kit', 69.00, 'QC-8341'),
  ('T-742', 'Andrea Navarro', '664-007-665', '20/11/2026', 'Mercado de Motores', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-883', 'ALBA SANTOS', '+34 738 03 79 22', '03/02/2026', 'Mercado de Motores', 'Off-Switch Mist 50 ml', 16.00, ''),
  ('T-716', 'Hugo García', '799-525-882', '08/09/2026', 'Mercado de Motores', 'Ritual Kit', 69.00, ''),
  ('T-860', 'Sara Díaz', '744 416 518', '07/12/2025', 'Mercado de San Fernando', 'Ritual Kit', 69.00, 'QC-5604'),
  ('T-784', 'Andrés Santos', '601-039-910', '03/05/2026', 'Mercado de Motores', 'Ritual Kit', 69.00, 'QC-3189'),
  ('T-836', 'Ruben Gonzalez', '626 772 961', '10/11/2026', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, 'QC-2371'),
  ('T-849', 'Pablo Díaz', '782555855', '29/03/2025', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-757', 'LUCÍA CRUZ', '654 885 034', '29/08/2025', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, 'QC-8864'),
  ('T-770', 'Marta Nunez', '670741813', '14/05/2026', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-822', 'ÍÑIGO PÉREZ', '+34 700 36 76 07', '30/09/2026', 'Pop-up Malasaña', 'Night Balm 50 ml', 28.00, 'QC-2176'),
  ('T-708', 'Paula Medina', '657586064', '12/08/2025', 'Mercado de San Fernando', 'Night Balm 50 ml', 28.00, ''),
  ('T-850', 'Elena Molina', '798 676 960', '06/12/2025', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, 'QC-8949'),
  ('T-775', 'Natalia Delgado', '727 221 450', '06/10/2026', 'Mercado de Motores', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-792', 'Cristina Sánchez', '676492480', '26/05/2026', 'Pop-up Malasaña', 'Ritual Kit', 69.00, ''),
  ('T-721', 'ANDREA ORTEGA', '+34 734 41 68 28', '23/06/2025', 'Mercado de Motores', 'Slow Body Oil 100 ml', 34.00, 'QC-7013'),
  ('T-814', 'Raquel Santos', '735-536-618', '30/03/2025', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, 'QC-6727'),
  ('T-769', 'JULIA SUÁREZ', '701032166', '06/03/2026', 'Mercado de San Fernando', 'Ritual Kit', 69.00, 'QC-2461'),
  ('T-862', 'Adrián Castillo', '+34 663 40 84 57', '23/06/2026', 'Feria Navideña Matadero', 'Off-Switch Mist 50 ml', 16.00, 'QC-4828'),
  ('T-834', 'javier díaz', '+34 768 50 78 08', '23/08/2026', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, 'QC-1726'),
  ('T-851', '613-928-391', '', '01/12/2025', 'Pop-up Malasaña', 'Night Balm 50 ml', 28.00, 'QC-9776'),
  ('T-817', 'Gonzalo Jiménez', '+34 774 31 84 77', '15/06/2026', 'Mercado de Motores', 'Off-Switch Mist 50 ml', 16.00, ''),
  ('T-740', 'Blanca Perez', '+34 793 04 47 87', '05/04/2026', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-785', 'Laura Santos', '736 754 454', '16/05/2026', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, 'QC-1155'),
  ('T-823', 'Gonzalo Gil', '+34 765 27 06 63', '12/10/2025', 'Mercado de Motores', 'Slow Body Oil 100 ml', 34.00, 'QC-6353'),
  ('T-828', 'NEREA DOMÍNGUEZ', '+34 694 11 22 32', '27/12/2025', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-774', 'carmen gutiérrez', '778309238', '15/03/2026', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, ''),
  ('T-750', 'Elena Martinez', '634-790-283', '22/12/2025', 'Mercado de Motores', 'Slow Body Oil 100 ml', 34.00, 'QC-3435'),
  ('T-727', 'Irene Alonso', '766440561', '29/11/2025', 'Feria Navideña Matadero', 'Off-Switch Mist 50 ml', 16.00, 'QC-6167'),
  ('T-844', 'MARTA LÓPEZ', '+34 796 08 76 57', '09/04/2025', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, 'QC-2418'),
  ('T-832', 'Alba Moreno', '661-297-050', '07/03/2026', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-798', 'Noelia Muñoz', '758 360 738', '13/10/2025', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, ''),
  ('T-794', 'RAQUEL MORENO', '618 299 097', '29/08/2026', 'Mercado de San Fernando', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-790', 'Irene Martínez', '758914869', '06/11/2026', 'Mercado de San Fernando', 'Slow Body Oil 100 ml', 34.00, 'QC-3814'),
  ('T-888', 'Noelia García', '724-898-640', '19/05/2025', 'Mercado de San Fernando', 'Night Balm 50 ml', 28.00, ''),
  ('T-720', 'Lucía Morales', '705 361 596', '03/03/2026', 'Mercado de San Fernando', 'Off-Switch Mist 50 ml', 16.00, 'QC-1123'),
  ('T-747', 'Sergio  Rodríguez', '761 958 442', '06/08/2025', 'Mercado de Motores', 'Ritual Kit', 69.00, ''),
  ('T-787', 'Cristina Diaz', '639 215 306', '07/03/2025', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, 'QC-3593'),
  ('T-865', 'SOFÍA GIL', '730 309 442', '03/02/2026', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, 'QC-9441'),
  ('T-742', 'Andrea Navarro', '664-007-665', '20/11/2026', 'Mercado de Motores', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-882', 'Alba Santos', '+34 738 03 79 22', '02/07/2026', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-803', 'Javier Santos', '+34 648 37 43 99', '05/11/2025', 'Feria Navideña Matadero', 'Night Balm 50 ml', 28.00, ''),
  ('T-810', 'Óscar Moreno', '673-521-051', '16/08/2025', 'Mercado de Motores', 'Night Balm 50 ml', 28.00, 'QC-8368'),
  ('T-887', 'Julia Núñez', '0034600715112', '19/03/2025', 'Pop-up Malasaña', 'Night Balm 50 ml', 28.00, ''),
  ('T-765', 'maría martínez', '646303584', '15/02/2026', 'Feria Navideña Matadero', 'Ritual Kit', 69.00, 'QC-2680'),
  ('T-762', 'Íñigo Ruiz', '619039102', '20/01/2026', 'Mercado de San Fernando', 'Night Balm 50 ml', 28.00, ''),
  ('T-880', 'Tomás Castillo', '630 015 684', '17/09/2025', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-854', 'maría cruz', '692 240 779', '22/10/2025', 'Mercado de Motores', 'Off-Switch Mist 50 ml', 16.00, 'QC-7638'),
  ('T-868', 'Sofía Sanz', '+34 777 22 51 11', '11/04/2026', 'Mercado de Motores', 'Night Balm 50 ml', 28.00, 'QC-3496'),
  ('T-739', 'sergio núñez', '780 093 714', '29/07/2026', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, 'QC-7658'),
  ('T-828', 'NEREA DOMÍNGUEZ', '+34 694 11 22 32', '27/12/2025', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-877', 'Blanca Álvarez', '+34 786 13 91 11', '22/04/2025', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-843', 'Sara Ramírez', '621-738-575', '29/12/2025', 'Mercado de Motores', 'Slow Body Oil 100 ml', 34.00, 'QC-5425'),
  ('T-782', 'Cristina Ruiz', '779 399 312', '18/11/2025', 'Mercado de San Fernando', 'Off-Switch Mist 50 ml', 16.00, ''),
  ('T-863', 'JORGE RUIZ', '+34 615 95 28 25', '03/08/2025', 'Pop-up Malasaña', 'Night Balm 50 ml', 28.00, 'QC-6287'),
  ('T-767', 'Óscar Prieto', '756224607', '18/04/2025', 'Mercado de Motores', 'Off-Switch Mist 50 ml', 16.00, ''),
  ('T-714', 'Victoria Morales', '+34 753 57 09 38', '01/11/2026', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-838', 'SARA GIL', '+34 727 27 38 70', '18/10/2025', 'Pop-up Malasaña', 'Ritual Kit', 69.00, 'QC-1955'),
  ('T-812', 'NATALIA PÉREZ', '731579265', '10/12/2025', 'Feria Navideña Matadero', 'Ritual Kit', 69.00, 'QC-3350'),
  ('T-744', 'íñigo cruz', '791799155', '19/10/2026', 'Mercado de Motores', 'Ritual Kit', 69.00, ''),
  ('T-859', 'Gonzalo Morales', '705-501-516', '06/07/2026', 'Feria Navideña Matadero', 'Off-Switch Mist 50 ml', 16.00, ''),
  ('T-726', 'Irene Alonso', '766440561', '13/10/2025', 'Pop-up Malasaña', 'Night Balm 50 ml', 28.00, 'QC-6167'),
  ('T-748', 'Óscar Martínez', '657 142 484', '30/08/2025', 'Mercado de Motores', 'Night Balm 50 ml', 28.00, ''),
  ('T-761', 'Mario Ortega', '791 726 248', '06/08/2026', 'Mercado de Motores', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-871', 'Lucía Guerrero', '+34 696 66 76 79', '25/11/2025', 'Mercado de San Fernando', 'Night Balm 50 ml', 28.00, 'QC-9841'),
  ('T-861', 'Andrea Morales', '612-258-797', '06/05/2026', 'Pop-up Malasaña', 'Ritual Kit', 69.00, ''),
  ('T-703', 'Andrea  Méndez', '743567123', '28/05/2026', 'Mercado de Motores', 'Off-Switch Mist 50 ml', 16.00, 'QC-9074'),
  ('T-751', 'Miriam Alvarez', '+34 784 13 40 83', '21/05/2026', 'Pop-up Malasaña', 'Ritual Kit', 69.00, ''),
  ('T-768', 'Alvaro Gonzalez', '+34 702 38 92 93', '24/12/2025', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, 'QC-9334'),
  ('T-709', 'Rocío López', '790767673', '29/07/2025', 'Pop-up Malasaña', 'Ritual Kit', 69.00, 'QC-7793'),
  ('T-879', 'Tomás Castillo', '630 015 684', '25/01/2026', 'Feria Navideña Matadero', 'Slow Body Oil 100 ml', 34.00, ''),
  ('T-846', 'Raquel Alvarez', '746658032', '03/04/2026', 'Pop-up Malasaña', 'Ritual Kit', 69.00, ''),
  ('T-820', 'MARTA GÓMEZ', '761-227-862', '09/03/2025', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, 'QC-2322'),
  ('T-718', 'BEATRIZ CANO', '+34 644 89 59 91', '02/10/2025', 'Pop-up Malasaña', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-818', 'Gonzalo Jiménez', '+34 774 31 84 77', '03/12/2025', 'Mercado de Motores', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-711', 'MARTA RAMOS', '611-142-758', '25/09/2025', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, 'QC-5038'),
  ('T-706', 'Álvaro Castillo', '+34 658 12 82 80', '20/07/2025', 'Mercado de Motores', 'Night Balm 50 ml', 28.00, ''),
  ('T-797', 'Paula Muñoz', '692-400-245', '01/01/2026', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-717', 'Beatriz Cano', '+34 644 89 59 91', '02/09/2026', 'Pop-up Malasaña', 'Off-Switch Mist 50 ml', 16.00, ''),
  ('T-808', 'Miriam Hernandez', '+34 616 95 83 88', '18/03/2025', 'Mercado de San Fernando', 'Ritual Kit', 69.00, ''),
  ('T-745', 'Claudia Jiménez', '745 540 428', '11/10/2025', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, 'QC-7478'),
  ('T-845', '+34 744 25 22 99', '', '15/09/2026', 'Mercado de Motores', 'Slow Body Oil 100 ml', 34.00, 'QC-7814'),
  ('T-772', 'carmen gutiérrez', '778309238', '27/05/2026', 'Mercado de San Fernando', 'Night Balm 50 ml', 28.00, ''),
  ('T-734', 'Tomas Hernandez', '781947654', '12/11/2025', 'Pop-up Malasaña', 'Night Balm 50 ml', 28.00, ''),
  ('T-864', 'sofía gil', '730 309 442', '13/11/2026', 'Mercado de San Fernando', 'Ritual Kit', 69.00, 'QC-9441'),
  ('T-764', 'Maria Molina', '696-794-563', '02/10/2025', 'Feria Navideña Matadero', 'Unplug Shower Oil 200 ml', 19.00, ''),
  ('T-852', 'Patricia Suarez', '667 532 256', '16/03/2025', 'Pop-up Malasaña', 'Slow Body Oil 100 ml', 34.00, '')
) v(ticket_id, customer_name, mobile, sold_at, market, product, amount_eur, stamp_card)
where not exists (select 1 from src_popup_tickets);

-- ===== 07_segments.sql
-- The saved segments that ship with the CRM (definitions, not rows).
insert into segment(name, description, criteria, activation)
select * from (values
  ('Body Oil refill due',
   'Bought Slow Body Oil or the Ritual Kit 45–75 days ago and has not bought it again. A 100 ml bottle lasts about two months.',
   '{"min_days_since_body_oil": 45, "max_days_since_body_oil": 75}'::jsonb,
   'Replenishment reminder (activation menu: known replacement cycle)'),
  ('Quiz prospects to convert',
   'Did the Ritual Quiz, opted in, never bought. The only audience where a first-order incentive is justified.',
   '{"lifecycle": ["prospect"]}'::jsonb,
   'Conversion sequence (activation menu: prospect with consent who never bought)'),
  ('Top 10% by value',
   'Customers in the top value decile. No discount: early access to the next launch instead.',
   '{"min_value_decile": 10}'::jsonb,
   'Early access, protects margin (activation menu: top decile by value)')
) v(name, description, criteria, activation)
where not exists (select 1 from segment);

-- ===== 08_write_api.sql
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

select resolve_identities();
