import Link from "next/link";
import { db } from "@/lib/supabase";
import { Card, PageTitle } from "@/components/ui";
import { int, pct } from "@/lib/format";
import { rerunResolution } from "./actions";

export const dynamic = "force-dynamic";

const WHY: Record<string, string> = {
  usable_email: "Caps every email audience QUIETA will ever build.",
  consent_email: "Caps it again. Legally, this is the real ceiling.",
  rows_collapsed: "What the CRM bought on day one: rows that turned out to be someone we already had.",
  unresolved: "Rows that matched nobody. Not failures: the size of the identity problem, stated honestly.",
  stale_24m: "The stale base. Re-permission or let go.",
  unreachable: "People QUIETA pays to store and cannot contact on any channel.",
};
const SQL: Record<string, string> = {
  usable_email: "select count(*) from contact_360 where email_norm is not null",
  consent_email: "select count(*) from contact_360 where reachable_email  -- email present AND latest email consent event is opt_in",
  rows_collapsed: "select (select count(*) from v_src_rows) - (select count(*) from contact)",
  unresolved: "select count(*) from contact_source_link where match_method in ('pass4_name_city_review','pass5_new')",
  stale_24m: "select count(*) from contact_360 where last_interaction_at < date '2026-12-10' - interval '24 months'",
  unreachable: "select count(*) from contact_360 where not reachable_email and not reachable_sms",
};

export default async function Quality() {
  const s = db();
  const [{ data: dq }, { data: reviews }, { data: runs }] = await Promise.all([
    s.from("data_quality").select("*").order("ord"),
    s.from("review_queue").select("review_id, reason, detail, status, contact_id, candidate_contact_id").order("status").order("review_id"),
    s.from("resolution_run").select("run_id, ran_at, counts").order("run_id", { ascending: false }).limit(5),
  ]);
  const m = Object.fromEntries((dq ?? []).map((r) => [r.metric, r]));
  const six = ["usable_email", "consent_email", "rows_collapsed", "unresolved", "stale_24m", "unreachable"];

  return (
    <>
      <PageTitle kicker="Data quality" title="Six numbers, each with its denominator">
        Every figure is a live query (the SQL is under each one and in <code>supabase/04_views.sql</code>). A number without its denominator is decoration.
      </PageTitle>
      <div className="grid gap-4 md:grid-cols-2 lg:grid-cols-3">
        {six.map((k) => {
          const r = m[k];
          if (!r) return null;
          return (
            <div key={k} className="rounded-xl border border-line bg-paper p-4">
              <div className="text-sm font-semibold">{r.label}</div>
              <div className="mt-1 flex items-baseline gap-2">
                <span className="font-serif text-4xl text-forest">{int(r.value)}</span>
                <span className="text-muted">/ {int(r.denominator)} {r.of_what}</span>
              </div>
              <div className="font-serif text-xl text-bronze">{pct(Number(r.value), Number(r.denominator))}</div>
              {k === "rows_collapsed" && m.merges && <div className="text-xs text-muted">incl. {m.merges.value} contacts merged later by pass 3</div>}
              <p className="mt-2 text-sm text-muted">{WHY[k]}</p>
              <details className="mt-2 text-xs"><summary className="cursor-pointer text-bronze">SQL</summary><code className="mt-1 block whitespace-pre-wrap rounded bg-cream p-2">{SQL[k]}</code></details>
            </div>
          );
        })}
      </div>

      <Card className="mt-6">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <h2 className="text-xl">Review queue · {int((reviews ?? []).filter((r) => r.status === "open").length)} open</h2>
          <form action={rerunResolution}><button className="rounded-lg border border-forest px-3 py-1.5 text-sm hover:bg-forest hover:text-cream">Re-run resolution (idempotent)</button></form>
        </div>
        <p className="mt-1 text-sm text-muted">Pass 4 and the flags. Nothing here is merged automatically: a same name in the same city is often a different person.</p>
        <div className="overflow-x-auto">
          <table className="mt-3 w-full text-sm">
            <thead className="text-left text-xs uppercase text-muted"><tr><th className="py-1">Reason</th><th>Status</th><th>Record</th><th>Might be</th><th>Detail</th></tr></thead>
            <tbody>
              {(reviews ?? []).map((r) => (
                <tr key={r.review_id} className="border-t border-line align-top">
                  <td className="py-1.5 pr-2 whitespace-nowrap">{r.reason.replaceAll("_", " ")}</td>
                  <td className="pr-2">{r.status === "open" ? <span className="font-semibold text-terra">open</span> : <span className="text-olive">auto-merged</span>}</td>
                  <td className="pr-2"><Link className="underline" href={`/contacts/${r.contact_id}`}>{r.contact_id}</Link></td>
                  <td className="pr-2">{r.candidate_contact_id !== r.contact_id ? <Link className="underline" href={`/contacts/${r.candidate_contact_id}`}>{r.candidate_contact_id}</Link> : "—"}</td>
                  <td className="text-muted">{r.detail}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </Card>

      <Card className="mt-6">
        <h2 className="text-xl">Resolution runs</h2>
        <p className="mt-1 text-sm text-muted">Running it again must create nothing new. That is what idempotent means, and it is checked here.</p>
        <table className="mt-2 w-full text-sm">
          <thead className="text-left text-xs uppercase text-muted"><tr><th className="py-1">Run</th><th>When</th><th className="text-right">New links</th><th className="text-right">Merges</th><th className="text-right">Live contacts</th></tr></thead>
          <tbody>
            {(runs ?? []).map((r) => (
              <tr key={r.run_id} className="border-t border-line">
                <td className="py-1.5">#{r.run_id}</td>
                <td>{new Date(r.ran_at).toLocaleString("en-GB", { timeZone: "Europe/Madrid" })}</td>
                <td className="num">{r.counts.new_links_this_run}</td>
                <td className="num">{r.counts.merges_this_run}</td>
                <td className="num">{r.counts.live_contacts}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </Card>
    </>
  );
}
