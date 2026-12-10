# Activation plan · QUIETA Cosmetics CRM

Every audience below is a saved **rule** in `segment` (JSON), counted live on `/segments` and exported with only
`contact_id, first_name, email, quiz_result, next_refill_due`. The consent floor (usable email + latest email event is an opt-in) is
applied inside the database function `segment_members()` and cannot be switched off from the interface. Counts are on the data frozen
at 10 Dec 2026.

## Segment 1 · Body Oil refill due (replenishment)

- **Activation menu row:** bought a product with a known replacement cycle → replenishment reminder.
- **Rule:** last Slow Body Oil 100 ml or Ritual Kit purchase between 45 and 75 days ago (a 100 ml bottle lasts ~60 evenings).
- **Count:** 21 match the rule, **10** after the consent floor.
- **Use:** a single reminder email with a one-click reorder link. Easiest revenue in the CRM.

## Segment 2 · Quiz prospects to convert (conversion)

- **Activation menu row:** prospect with consent who never bought → conversion sequence.
- **Rule:** lifecycle = prospect.
- **Count:** 185 prospects, **120** after the consent floor.
- **Use:** three emails over 10 days built on their quiz result; the only audience where a first-order incentive is justified.

## Also built · Top 10% by value

- **Rule:** value decile ≥ 10 among buyers. **Count:** 33, **21** consented.
- **Use:** early access to the next launch, no discount, to protect margin.

## Journey trigger · Body Oil refill reminder

| | |
|---|---|
| **Event that starts it** | Day 50 after the contact's latest Slow Body Oil 100 ml or Ritual Kit purchase (`days_since_body_oil = 50`), checked once a day. |
| **Who enters** | Live contacts with a usable email and a current email opt-in. |
| **Who is excluded** | Bought Body Oil/Kit again since (clock resets) · any purchase in the last 14 days · an open "shared email" review · received this reminder in the last 90 days. |
| **Messages** | Day 50: "Your Body Oil is running low", reorder link, Refill Club −15% shown once. Day 60: one reminder only if no purchase. Exit on purchase or day 75. |
| **Control group** | 10% held out, fixed per person (`contact_id % 10 = 0`), so the same person is always in or out. They get nothing. |
| **How we know it worked** | Body Oil repurchase within 30 days of entry, treated vs control; revenue per entrant. Success = treated ≥ 5 points above control after 8 weeks, unsubscribes < 0.5% per send. |

Nothing is sent: the CRM's job is to produce the right audience every day and to say how we would measure it.
