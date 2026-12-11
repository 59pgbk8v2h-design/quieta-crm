import Link from "next/link";
import { notFound } from "next/navigation";
import { db } from "@/lib/supabase";
import { A, Card, ConsentBadge, PageTitle, StageBadge } from "@/components/ui";
import { day, eur, int, METHOD_LABEL, SOURCE_LABEL } from "@/lib/format";

export const dynamic = "force-dynamic";

const RAW: Record<string, { table: string; cols: string }> = {
  web_orders: { table: "src_web_orders", cols: "raw_row_id, order_id, customer_name, email, phone, ordered_at, product, amount_eur, shipping_city, accepts_marketing" },
  quiz_signups: { table: "src_quiz_signups", cols: "raw_row_id, signup_id, first_name, email, quiz_result, newsletter_optin, signed_up_on, unsubscribed_on" },
  popup_tickets: { table: "src_popup_tickets", cols: "raw_row_id, ticket_id, customer_name, mobile, sold_at, market, product, amount_eur" },
};

export default async function ContactDetail({ params }: { params: Promise<{ id: string }> }) {
  const { id: raw } = await params;
  const id = Number(raw);
  if (!Number.isInteger(id)) notFound();
  const s = db();

  const { data: base } = await s.from("contact").select("contact_id, merged_into, created_by_rule, created_at").eq("contact_id", id).maybeSingle();
  if (!base) notFound();
  if (base.merged_into) {
    const { data: m } = await s.from("merge_log").select("rule, evidence, merged_at").eq("loser_id", id).maybeSingle();
    return (
      <>
        <PageTitle kicker={`Contact ${id}`} title="This identifier was merged">
          Contact {id} turned out to be the same person as contact {base.merged_into}. The old number is kept, pointing at the survivor, so
          anything that still references it resolves.
        </PageTitle>
        <Card>
          <p>Rule: <b>{m?.rule}</b></p>
          <p className="text-sm text-muted">{m?.evidence}</p>
          <p className="mt-3"><A href={`/contacts/${base.merged_into}`}>Open contact {base.merged_into} →</A></p>
        </Card>
      </>
    );
  }

  const [{ data: c }, { data: timeline }, { data: links }, { data: consents }, { data: merged }, { data: reviews }] = await Promise.all([
    s.from("contact_360").select("*").eq("contact_id", id).single(),
    s.from("interaction").select("occurred_at, type, product, amount_eur, channel, source_name, source_record_id").eq("contact_id", id).order("occurred_at", { ascending: false }),
    s.from("contact_source_link").select("source_name, source_row_id, match_method, match_score, first_contact_id").eq("contact_id", id).order("source_name"),
    s.from("consent_event").select("channel, status, occurred_at, source_name, source_record_id").eq("contact_id", id).order("occurred_at", { ascending: false }),
    s.from("merge_log").select("loser_id, rule, evidence, merged_at").eq("winner_id", id),
    s.from("review_queue").select("reason, detail, status, contact_id, candidate_contact_id").or(`contact_id.eq.${id},candidate_contact_id.eq.${id}`),
  ]);
  if (!c) notFound();

  // the raw source rows, exactly as they arrived
  const rawRows: Record<string, Record<string, unknown>> = {};
  await Promise.all(
    Object.entries(RAW).map(async ([src, { table, cols }]) => {
      const ids = (links ?? []).filter((l) => l.source_name === src).map((l) => l.source_row_id);
      if (!ids.length) return;
      const { data } = await s.from(table).select(cols).in("raw_row_id", ids);
      for (const r of (data ?? []) as unknown as Record<string, unknown>[]) rawRows[`${src}#${r.raw_row_id}`] = r;
    }),
  );

  const name = [c.first_name, c.last_name].filter(Boolean).join(" ") || "No usable name";
  const facts: [string, React.ReactNode][] = [
    ["Email (normalised)", c.email_norm ?? "—"],
    ["Phone (normalised)", c.phone_norm ?? "—"],
    ["City", c.city ?? "—"],
    ["Quiz result", c.quiz_result ?? "—"],
    ["First seen", day(c.first_seen_at)],
    ["Acquired through", SOURCE_LABEL[c.acquisition_source] ?? "—"],
  ];
  const derived: [string, React.ReactNode][] = [
    ["Purchases", int(c.purchases)],
    ["Total spend", eur(c.total_spend_eur)],
    ["Last purchase", c.last_purchase_at ? `${day(c.last_purchase_at)} · ${c.days_since_last_purchase} days ago` : "never"],
    ["Value decile", c.value_decile ?? "— (not a buyer)"],
    ["Last Body Oil / Kit", c.last_body_oil_at ? day(c.last_body_oil_at) : "never"],
    ["Refill due", c.next_refill_due ? day(c.next_refill_due) : "—"],
    ["Bought online / at stall", `${c.online_purchases} / ${c.popup_purchases}`],
  ];

  return (
    <>
      <PageTitle kicker={`Contact ${c.contact_id} · minted by ${c.created_by_rule.replace("_", " ")}`} title={name}>
        <span className="inline-flex flex-wrap items-center gap-2">
          <StageBadge stage={c.lifecycle_stage} /> <ConsentBadge email={c.consent_email} sms={c.consent_sms} />
          <span className="text-sm">{(c.sources as string[]).map((x) => SOURCE_LABEL[x]).join(" + ")} · {c.source_rows} source rows</span>
        </span>
      </PageTitle>

      <div className="grid gap-4 lg:grid-cols-3">
        <Card>
          <h2 className="text-lg">What is true about them</h2>
          <dl className="mt-2 text-sm">{facts.map(([k, v]) => <div key={k} className="flex justify-between gap-3 border-t border-line py-1.5"><dt className="text-muted">{k}</dt><dd className="text-right">{v}</dd></div>)}</dl>
        </Card>
        <Card>
          <h2 className="text-lg">Computed, never typed</h2>
          <dl className="mt-2 text-sm">{derived.map(([k, v]) => <div key={k} className="flex justify-between gap-3 border-t border-line py-1.5"><dt className="text-muted">{k}</dt><dd className="text-right">{v}</dd></div>)}</dl>
        </Card>
        <Card>
          <h2 className="text-lg">Consent evidence</h2>
          <p className="mt-1 text-xs text-muted">Latest event per channel wins. No event = no consent.</p>
          <ul className="mt-2 space-y-1 text-sm">
            {(consents ?? []).length === 0 && <li className="text-muted">No consent recorded. Cannot enter any audience.</li>}
            {(consents ?? []).map((e, i) => (
              <li key={i} className="flex justify-between gap-2 border-t border-line py-1">
                <span><b className={e.status === "opt_in" ? "text-olive" : "text-terra"}>{e.status.replace("_", "-")}</b> {e.channel}</span>
                <span className="text-muted">{day(e.occurred_at)} · {SOURCE_LABEL[e.source_name]} {e.source_record_id}</span>
              </li>
            ))}
          </ul>
        </Card>
      </div>

      <Card className="mt-4">
        <h2 className="text-lg">Timeline · every source on one line</h2>
        <table className="mt-2 w-full text-sm">
          <thead className="text-left text-xs uppercase text-muted"><tr><th className="py-1">Date</th><th>What</th><th>Product</th><th className="text-right">Amount</th><th className="pl-4">Where</th><th>Source id</th></tr></thead>
          <tbody>
            {(timeline ?? []).map((t) => (
              <tr key={t.source_record_id} className="border-t border-line">
                <td className="py-1.5 whitespace-nowrap">{day(t.occurred_at)}</td>
                <td>{t.type === "purchase" ? "Purchase" : "Ritual Quiz"}</td>
                <td>{t.product}</td>
                <td className="num">{t.amount_eur ? eur(t.amount_eur) : ""}</td>
                <td className="pl-4">{t.channel === "online" ? "Online shop" : t.channel === "popup" ? "Pop-up stall" : "Website"}</td>
                <td className="font-mono text-xs text-muted">{t.source_record_id}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </Card>

      <Card className="mt-4">
        <h2 className="text-lg">Sources resolved into this contact</h2>
        <p className="mt-1 text-xs text-muted">The rows exactly as each system exported them, and the rule that joined each one. This is the answer to “why do you think these are the same person?”</p>
        <div className="overflow-x-auto">
          <table className="mt-2 w-full text-sm">
            <thead className="text-left text-xs uppercase text-muted"><tr><th className="py-1">Source</th><th>As it arrived</th><th>Matched by</th><th className="text-right">Score</th></tr></thead>
            <tbody>
              {(links ?? []).map((l) => {
                const r = rawRows[`${l.source_name}#${l.source_row_id}`] ?? {};
                const shown = Object.entries(r).filter(([k]) => k !== "raw_row_id").map(([k, v]) => `${k}: ${v === "" || v === null ? "∅" : JSON.stringify(v)}`).join(" · ");
                return (
                  <tr key={`${l.source_name}${l.source_row_id}`} className="border-t border-line align-top">
                    <td className="py-1.5 pr-3 whitespace-nowrap font-semibold">{SOURCE_LABEL[l.source_name]}</td>
                    <td className="pr-3 font-mono text-xs">{shown}</td>
                    <td className="pr-3 whitespace-nowrap">{METHOD_LABEL[l.match_method] ?? l.match_method}{l.first_contact_id !== id && <span className="text-xs text-muted"> (was {l.first_contact_id})</span>}</td>
                    <td className="num">{Number(l.match_score).toFixed(2)}</td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      </Card>

      {((merged ?? []).length > 0 || (reviews ?? []).length > 0) && (
        <Card className="mt-4">
          <h2 className="text-lg">Merges and open questions</h2>
          <ul className="mt-2 space-y-1 text-sm">
            {(merged ?? []).map((m) => <li key={m.loser_id}>Absorbed contact <Link className="underline" href={`/contacts/${m.loser_id}`}>{m.loser_id}</Link> · {m.rule} · {m.evidence}</li>)}
            {(reviews ?? []).map((r, i) => <li key={i}><b>{r.status === "open" ? "Open review" : "Auto-merged, flagged"}:</b> {r.detail}{r.candidate_contact_id !== r.contact_id && <> · compare <Link className="underline" href={`/contacts/${r.contact_id === id ? r.candidate_contact_id : r.contact_id}`}>{r.contact_id === id ? r.candidate_contact_id : r.contact_id}</Link></>}</li>)}
          </ul>
        </Card>
      )}
    </>
  );
}
