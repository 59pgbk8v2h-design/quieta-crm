# Data model · QUIETA Cosmetics CRM

## What a customer is

**One person**, customer or prospect, in one table. A prospect is someone who did the Ritual Quiz (or bought nothing yet); a
customer has at least one purchase. They are told apart by a computed `lifecycle_stage`, never by living in different tables.
QUIETA sells to individuals, so there is no company above the person.

## Entities

| Table | One row is | Key | Important fields |
|---|---|---|---|
| `contact` | one person | `contact_id`, minted by the CRM from 10001, never changes, never reused | `email_norm` (unique), `phone_norm`, `first_name`, `last_name`, `name_norm`, `city`, `merged_into`, `created_by_rule` |
| `src_web_orders` | one online order, as exported | `raw_row_id` (load surrogate) · source id `order_id` | `customer_name`, `email`, `phone`, `ordered_at` (yyyy-mm-dd HH:MM), `product`, `amount_eur`, `accepts_marketing`, `sms_optin` |
| `src_quiz_signups` | one Ritual Quiz signup | `raw_row_id` · `signup_id` | `first_name`, `email`, `quiz_result`, `newsletter_optin`, `signed_up_on`, `unsubscribed_on` — **no phone** |
| `src_popup_tickets` | one stall till ticket | `raw_row_id` · `ticket_id` | `customer_name`, `mobile`, `sold_at` (dd/mm/yyyy), `market`, `product`, `amount_eur` — **no email** |
| `contact_source_link` | one source row resolved into one person | `link_id`; unique (`source_name`, `source_row_id`) | `contact_id` (now), `first_contact_id` (when first resolved), `match_method`, `match_score` |
| `interaction` | one thing that happened | `interaction_id`; unique (`source_name`, `source_record_id`) | `contact_id`, `occurred_at`, `type` (purchase, quiz_signup), `product`, `amount_eur`, `channel` |
| `consent_event` | one opt-in or opt-out, with its proof | `consent_event_id` | `contact_id`, `channel` (email, sms), `status`, `occurred_at`, `source_name`, `source_record_id` |
| `review_queue` | one suspected match for a human | `review_id` | `reason`, `contact_id`, `candidate_contact_id`, `status` |
| `merge_log` | one merge | `merge_id`; unique `loser_id` | `winner_id`, `rule`, `evidence` |
| `segment` | one saved rule | `segment_id` | `criteria` (JSON), never a list of people |

Business layer on top of the core: `quiz_result` (which ritual step the person chose), the **Body Oil refill clock**
(`last_body_oil_at`, `next_refill_due` = +60 days, because a 100 ml bottle lasts about two months), and online vs stall purchases.

## Relationships

- One contact has many interactions; an interaction belongs to exactly one contact.
- One contact has many consent events; current consent = the latest event per channel. No event, no consent.
- One contact has many source links; a source row resolves to **at most one** contact (unique constraint).
- The three source tables never point at a contact. They join only through `contact_source_link`, because the join is a decision.
- A merged contact is not deleted: `merged_into` points at the survivor, its links keep `first_contact_id`, and `merge_log` keeps the
  evidence, so the merge can be explained and reversed. Every list filters `merged_into is null`.
- Derived attributes (purchases, spend, recency, value decile, lifecycle, consent, reachability) live in the `contact_360` view and
  are never typed by hand.

## Why the email is not the key

People change it (12 of our invented customers used a second, work email), families share one (5 shared addresses), and the stall
till never collects it (195 rows). The email is how we **find** someone; `contact_id` is who they **are**.

## Normalisation (on the way in; sources are never edited)

| Field | Rule | Unusable → |
|---|---|---|
| Email | trim, lower-case, drop `+tag`. Gmail dots kept: removing them is only right for one provider. Must look like `x@y.zz` | `null` |
| Phone | digits only, drop `34`/`0034`, must be 9 digits starting with 6 or 7 → `+34…` | `null` |
| Name | trim, collapse spaces, lower-case, remove accents (comparison only; display keeps the original). Contains a digit → it is a phone in the wrong box | `null` |
| Date | `yyyy-mm-dd HH:MM`, `yyyy-mm-dd`, `dd/mm/yyyy`, Madrid time; date-only values at noon so they never slip a day | `null` |

## Identity rule (counts from the current data)

| Pass | Rule | Action | Rows |
|---|---|---|---|
| — | Exact duplicate row (same source id twice) | same contact, interaction stored once | 15 |
| 1 | Same normalised email | merge automatically, score 1.00 | 725 |
| 2 | No usable email, same normalised phone | merge automatically, score 0.95 | 92 |
| 3 | Same phone on two contacts with different emails | merge (older id survives) and flag, score 0.80 | 19 rows, 12 merges |
| 4 | Same full name + same city, nothing else shared | own contact + review queue, score 0.50 | 19 |
| 5 | Nothing matched | own contact, score 0.00 | 107 |
| | **Total** | | **977 rows → 523 people** |

Flag without split: one email used by two different first names (a shared family address) stays one contact and goes to review (5).

Order matters: passes run strongest first; a row resolved by an earlier pass is never reconsidered; the routine is idempotent
(a second run creates 0 links and 0 merges — checked on `/quality`).

## Checked against the ground truth

`node scripts/test_db.mjs` rebuilds everything in memory and compares with `data/ground_truth.csv` (470 invented people):

- **Wrong merges: 5**, all of them the 5 injected shared family emails, and all 5 are flagged in the review queue.
- **People split across more than one contact: 57.** 29 did the quiz (no phone) and bought only at a stall: no rule can link them
  without a shared identifier, and guessing would be worse. 15 sit in the pass-4 review queue as true matches. The rest bought
  online without leaving a phone, so the stall ticket has nothing to match on.
- **Pass-4 queue: 19 items, 15 the same person, 4 different people with the same name** — exactly why it is not automatic.
