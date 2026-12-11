# AI log

**Tools used:** Claude (Anthropic), through claude.ai, for the data generator, the SQL, the Next.js screens, the deployment steps
in the browser and first drafts of these documents. Everything was checked against the ground truth file and the live site.

> Before handing in: read this page and rewrite it in your own words. Add anything you changed or decided yourself. The brief marks
> whether *you* were steering, and in the video you must explain the identity rule from memory with the code closed.

## What I asked for and got straight away

- A generator for three source exports with defects I specified (mixed-case emails, five phone formats, three date formats, emails
  missing, phones typed into the name field, exact duplicate rows, two emails per phone, shared family emails, namesakes) and a
  list of exactly what was injected (`data/defects.md`) to use as ground truth.
- The schema with the link table and the merge trail, and normalisation functions that return `null` instead of guessing.
- The four screens, plain Tailwind, server-rendered.

## What it got confidently wrong, and how it was caught

**The shared family email check flagged 2 of 5.** The resolution routine first "filled the gaps" on the existing contact (when the
contact only had a first name, it copied in the full name from the new row) and only *then* compared first names. So when Sara's
mother signed up with Sara's email, the contact's name was overwritten with the mother's name and the check compared the mother's
name with itself: no conflict. It looked fine — the code ran, the queue was not empty. It was caught only because the ground truth
said 5 households were injected and the queue showed 2. Fix: check for the conflict first, and only fill gaps when the names agree.

**Dates slipped one day.** `31/12/2025` came back as 30 December. Date-only values were stored at midnight Madrid time, which is
23:00 the previous day in UTC, and the database works in UTC. Caught by a unit test on the date parser. Fix: store date-only values
at noon Madrid time.

**Order times slipped two hours, but only on the live site.** The fix above covered date-only values; timestamps with
a time (`2025-07-22 20:18`) were converted to Madrid time twice, so an evening order showed up the next morning. The local
test database and the cloud one disagreed on nothing else, so nothing failed: it was spotted by reading one contact's timeline
next to its raw source row on the deployed site. Fix: read the wall-clock time as Madrid time once, plus a unit test for it,
then rebuild the resolution from the untouched sources (`supabase/maintenance_reset_resolution.sql`).

**Two platform surprises:** the Next.js 16 starter turns on a new caching mode by default that conflicts with pages that must read
live data on every request (turned off in `next.config.ts`), and new Supabase projects no longer expose new tables to the API
automatically (explicit `grant` statements in `supabase/05_security.sql`).

## Design decisions (check you agree with each one: you will have to defend them)

- The business, the three sources and which identifier each carries (the quiz has no phone; the stall has no email).
- Pass 4 is a review queue, not a merge. The test proves why: 4 of its 19 items are different people with the same name.
- No Gmail-dot stripping, and no fuzzy names anywhere in the automatic passes.
- Consent as dated evidence (`consent_event`), latest event wins, enforced inside the database, never a tick box.
- The export only carries five columns.

## One thing I understand now that I did not before

A number that looks reasonable is not evidence. The resolution routine produced believable totals before *and* after the household
bug; only an independent count (the injected-defect list) could tell them apart.
