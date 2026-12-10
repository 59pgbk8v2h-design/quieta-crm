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
