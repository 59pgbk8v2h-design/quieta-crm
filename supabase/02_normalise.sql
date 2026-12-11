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
