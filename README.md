# QUIETA Cosmetics · CRM

**Live:** https://quieta-crm.vercel.app · **Data:** invented, every name, email and phone is fictional · **Frozen at:** 10 Dec 2026

## The business and the problem

QUIETA Cosmetics sells hemp-seed body care (Shower Oil, Body Oil, Night Balm, Mist, the Ritual Kit) in three places that do not talk
to each other: the **online shop**, the **Ritual Quiz** on the website (where most people first leave an email) and a **till at pop-up
stalls** in Madrid markets (where people leave a phone, never an email). The same woman can do the quiz in March, buy at a stall in May
and reorder online in July, and today she is three strangers. QUIETA cannot tell who is due a Body Oil refill, cannot count its real
customers (977 source rows, but far fewer people), and cannot be sure who it may email: an unsubscribe in the quiz never reaches the
shop list. This CRM gives every person one identifier, resolves every source row onto it with a written rule, and keeps everyone
without consent out of every audience.

## The model in one picture

```
src_web_orders ─┐
src_quiz_signups ├─> contact_source_link ──N:1──> contact (contact_id, minted) ──1:N──> interaction
src_popup_tickets┘   (rule + score per row)          │  merged_into → survivor   ──1:N──> consent_event
                                                      └── contact_360 view: lifecycle, spend, recency, decile, consent
                                                           segment (JSON rule) ─> segment_members(): consent floor always on
```
Full page: [docs/data-model.md](docs/data-model.md)

## The identity rule in five lines

1. **Same normalised email** → same person (725 rows).
2. **No email, same normalised phone** → same person (92 rows).
3. **Same phone on two contacts with different emails** → merged and flagged (12 merges, 19 rows).
4. **Same full name + same city, nothing else shared** → its own contact, sent to a human (19 rows). Never merged by a machine: 4 of those 19 are different people with the same name.
5. **Nothing matched** → its own contact, counted (107 rows). Plus 15 exact duplicate rows (an export run twice) linked once, revenue counted once.

977 source rows → **523 people**. Against the ground truth (470 invented people): **0 wrong automatic merges** except 5 shared family emails, all 5 flagged for review.

## Six quality numbers (live on `/quality`)

| Number | Value | Share |
|---|---|---|
| Contacts with a usable email | 397 / 523 | 75.9% |
| Contacts with email consent today | 253 / 523 | 48.4% |
| Source rows that resolved into an existing person | 442 / 977 | 45.2% |
| Source rows that matched nobody (pass 4 + 5) | 126 / 977 | 12.9% |
| Contacts with no interaction in 24 months | 59 / 523 | 11.3% |
| Contacts reachable on no channel | 239 / 523 | 45.7% |

**What the business should do:** almost half the base cannot be contacted at all, mostly stall buyers with no email. Offer a reason to
leave an email at the stall (a refill reminder, the stamp card in digital form) before spending on more acquisition.

## Activation

Two working segments (Body Oil refill due, Quiz prospects to convert) plus Top 10% by value, and one journey trigger (the Body Oil
refill reminder, with exclusions and a 10% control group). See [docs/activation-plan.md](docs/activation-plan.md) and `/segments`.

## What I would build next

A review screen that lets a person accept or reject a pass-4 match (and an un-merge button that uses `merge_log`), a phone field in
the quiz so quiz people can be linked to stall buyers, and a scheduled daily run of the refill trigger.

## Hand-in

| | |
|---|---|
| Data model | [docs/data-model.md](docs/data-model.md) |
| Activation plan | [docs/activation-plan.md](docs/activation-plan.md) |
| AI log | [docs/ai-log.md](docs/ai-log.md) |
| Video script | [docs/video-script.md](docs/video-script.md) |
| Injected defects (ground truth) | [data/defects.md](data/defects.md) |

## Run it yourself

The live site runs on Vercel (project `quieta-crm`) against a Supabase project in West EU, with two environment
variables: `NEXT_PUBLIC_SUPABASE_URL` and `NEXT_PUBLIC_SUPABASE_ANON_KEY` (the publishable key, safe in a browser
because RLS only allows reads). Every push to `main` deploys.


1. Create a free Supabase project. In the SQL editor run `supabase/setup_all.sql` (schema, functions, seed data, segments, then one resolution run).
2. `cp .env.example .env.local` and fill in the project URL and the anon (publishable) key from Project Settings → API. Never commit `.env.local`.
3. `npm install && npm run dev`. Deploy by importing the repo in Vercel and adding the same two variables.
4. Change the data: `python3 data/generate.py && python3 scripts/build_seed.py && ./scripts/build_setup.sh`.
5. Check the rule against the ground truth without any server: `node scripts/test_db.mjs`.

Stack: Next.js 16 (App Router, TypeScript, Tailwind) · Supabase Postgres · Vercel. Row Level Security is on: the public key can only
read. The two writes (save a segment, re-run resolution) go through narrow `security definer` functions in
`supabase/08_write_api.sql`, so no secret key lives on the web server.
