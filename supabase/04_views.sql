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
