import { db } from "@/lib/supabase";
import { Card, PageTitle } from "@/components/ui";
import { int, pct } from "@/lib/format";

export const dynamic = "force-dynamic";

const PASSES = [
  ["1", "pass1_email", "Same normalised email", "Email trimmed, lower-cased, “+tag” removed. Gmail dots are NOT removed: that rule is true for one provider only.", "High · merge automatically"],
  ["2", "pass2_phone", "No usable email, same normalised phone", "Phone reduced to +34 and 9 digits starting with 6 or 7. Anything else is unusable, not guessed.", "High · merge automatically"],
  ["3", "pass3_phone_merge", "Same phone on two contacts that have different emails", "One person, two addresses (personal and work). The older id survives; the other is kept, pointing at it.", "Medium · merge and flag"],
  ["4", "pass4_name_city_review", "Same full name and same city, nothing else shared", "Becomes its own contact and goes to the review queue. Never merged by a machine.", "Low · human review"],
  ["5", "pass5_new", "Nothing matched", "Its own contact. Counted, not hidden.", "—"],
];

const TABLES = [
  ["contact", "one person, customer or prospect", "contact_id (minted, never changes) · email_norm · phone_norm · name · city · merged_into"],
  ["src_web_orders", "one online order, as exported", "raw_row_id · order_id · customer_name · email · phone · ordered_at · product · amount_eur · accepts_marketing"],
  ["src_quiz_signups", "one Ritual Quiz signup, as exported", "raw_row_id · signup_id · first_name · email · quiz_result · newsletter_optin · unsubscribed_on"],
  ["src_popup_tickets", "one stall till ticket, as exported", "raw_row_id · ticket_id · customer_name · mobile · sold_at · product · amount_eur"],
  ["contact_source_link", "one source row resolved into one person", "contact_id · first_contact_id · source_name · source_row_id · match_method · match_score"],
  ["interaction", "one thing that happened", "contact_id · occurred_at · type · product · amount_eur · channel · source_record_id"],
  ["consent_event", "one opt-in or opt-out, with its proof", "contact_id · channel · status · occurred_at · source_name · source_record_id"],
  ["review_queue / merge_log", "suspected matches and every merge, so both can be explained and undone", "contact_id · candidate_contact_id · reason · rule · evidence"],
  ["segment", "a saved rule, never a list", "segment_id · name · criteria (JSON)"],
];

export default async function Model() {
  const { data: run } = await db().from("resolution_run").select("counts").order("run_id", { ascending: false }).limit(1).maybeSingle();
  const by = (run?.counts?.links_by_method ?? {}) as Record<string, number>;
  const rows = (run?.counts?.source_rows ?? 0) as number;

  return (
    <>
      <PageTitle kicker="Identity rule & data model" title="How two rows become one person">
        The CRM mints its own number for each person. Email, phone and name are only used to find someone: people change emails, families share
        one, and the stall till never collects them. Passes run in order, strongest signal first, and a row resolved by an earlier pass is never reconsidered.
      </PageTitle>

      <div className="overflow-x-auto rounded-xl border border-line bg-paper">
        <table className="w-full text-sm">
          <thead className="bg-cream text-left text-xs uppercase text-muted">
            <tr><th className="px-3 py-2">Pass</th><th className="px-3 py-2">Rule</th><th className="px-3 py-2">How the values are compared</th><th className="px-3 py-2">Confidence</th><th className="px-3 py-2 text-right">Rows</th></tr>
          </thead>
          <tbody>
            {PASSES.map(([n, k, rule, how, conf]) => (
              <tr key={k} className="border-t border-line align-top">
                <td className="px-3 py-2 font-serif text-2xl text-bronze">{n}</td>
                <td className="px-3 py-2 font-semibold">{rule}</td>
                <td className="px-3 py-2 text-muted">{how}</td>
                <td className="px-3 py-2 whitespace-nowrap">{conf}</td>
                <td className="num px-3 py-2">{int(by[k] ?? 0)}<div className="text-xs text-muted">{pct(by[k] ?? 0, rows)}</div></td>
              </tr>
            ))}
            <tr className="border-t border-line align-top">
              <td className="px-3 py-2 font-serif text-2xl text-bronze">·</td>
              <td className="px-3 py-2 font-semibold">Exact duplicate row</td>
              <td className="px-3 py-2 text-muted">Same source id twice (an export that ran twice). Linked to the same person; the interaction is stored once, so revenue is not doubled.</td>
              <td className="px-3 py-2">Certain</td>
              <td className="num px-3 py-2">{int(by.exact_duplicate ?? 0)}</td>
            </tr>
          </tbody>
        </table>
      </div>
      <p className="mt-2 text-sm text-muted">Also flagged, never split by a machine: one email used by two different first names (a shared family address). The person stays one contact until somebody checks.</p>

      <div className="mt-6 grid gap-4 lg:grid-cols-2">
        <Card>
          <h2 className="text-xl">The tables</h2>
          <ul className="mt-2 space-y-2 text-sm">
            {TABLES.map(([t, one, cols]) => (
              <li key={t} className="border-t border-line pt-2">
                <code className="font-semibold text-forest">{t}</code> <span className="text-muted">· one row is {one}</span>
                <div className="text-xs text-ink/70">{cols}</div>
              </li>
            ))}
          </ul>
        </Card>
        <Card>
          <h2 className="text-xl">How they connect</h2>
          <svg viewBox="0 0 420 300" className="mt-2 w-full" role="img" aria-label="Data model diagram">
            {[
              [10, 20, "src_web_orders"], [10, 75, "src_quiz_signups"], [10, 130, "src_popup_tickets"],
              [150, 75, "contact_source_link"], [300, 75, "contact"], [300, 170, "interaction"], [300, 230, "consent_event"], [150, 230, "segment (rules)"],
            ].map(([x, y, t]) => (
              <g key={t as string}>
                <rect x={x as number} y={y as number} width="115" height="34" rx="6" fill={t === "contact" ? "#1e2b25" : "#fbf9f4"} stroke="#b98949" />
                <text x={(x as number) + 57} y={(y as number) + 21} textAnchor="middle" fontSize="10.5" fill={t === "contact" ? "#f3efe6" : "#2f352d"}>{t as string}</text>
              </g>
            ))}
            {[[125, 37, 150, 92], [125, 92, 150, 92], [125, 147, 150, 92]].map(([a, b, c, d], i) => <line key={i} x1={a} y1={b} x2={c} y2={d} stroke="#67755e" />)}
            <line x1="265" y1="92" x2="300" y2="92" stroke="#67755e" />
            <line x1="357" y1="109" x2="357" y2="170" stroke="#67755e" />
            <path d="M415 92 C 430 92 430 214 357 230" fill="none" stroke="#67755e" />
            <line x1="207" y1="247" x2="300" y2="187" stroke="#67755e" strokeDasharray="4 3" />
            <text x="270" y="86" fontSize="9" fill="#b98949">N:1</text>
            <text x="362" y="145" fontSize="9" fill="#b98949">1:N</text>
            <text x="128" y="28" fontSize="9" fill="#b98949">1:0..1</text>
            <text x="215" y="215" fontSize="9" fill="#67755e">filters contact_360</text>
          </svg>
          <ul className="mt-2 space-y-1 text-sm">
            <li>One contact has many interactions; an interaction belongs to exactly one contact.</li>
            <li>One contact has many source links; a source row resolves to at most one contact.</li>
            <li>Sources never point at a contact directly: they join only through the link table, because the join is a decision and decisions get recorded.</li>
            <li>A merged contact stays in the table with <code>merged_into</code> set. Every list filters <code>merged_into is null</code>.</li>
            <li>Lifecycle, spend, recency, value decile and consent are computed in the <code>contact_360</code> view, never typed.</li>
          </ul>
        </Card>
      </div>
    </>
  );
}
