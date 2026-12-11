-- Maintenance: throw away every resolution result and resolve again from the untouched sources.
-- Use after changing a rule or a normalisation function. Sources and saved segments are kept.
truncate review_queue, merge_log, consent_event, interaction, contact_source_link, resolution_run restart identity;
delete from contact;
alter table contact alter column contact_id restart with 10001;
select resolve_identities();
