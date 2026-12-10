import Link from "next/link";
import { db } from "@/lib/supabase";
import { ConsentBadge, PageTitle, StageBadge } from "@/components/ui";
import { eur, int, SOURCE_LABEL } from "@/lib/format";

export const dynamic = "force-dynamic";
const PAGE = 25;

export default async function Contacts({ searchParams }: { searchParams: Promise<{ q?: string; stage?: string; page?: string }> }) {
  const sp = await searchParams;
  const q = (sp.q ?? "").replace(/[^\p{L}\p{N}@.+\- ]/gu, "").trim();
  const stage = sp.stage ?? "";
  const page = Math.max(1, Number(sp.page ?? 1) || 1);

  let query = db()
    .from("contact_360")
    .select("contact_id, first_name, last_name, email_norm, phone_norm, city, lifecycle_stage, consent_email, consent_sms, purchases, total_spend_eur, sources", { count: "exact" })
    .order("contact_id")
    .range((page - 1) * PAGE, page * PAGE - 1);
  if (q) {
    const digits = q.replace(/\D/g, "");
    const ors = [`first_name.ilike.%${q}%`, `last_name.ilike.%${q}%`, `email_norm.ilike.%${q.toLowerCase()}%`];
    if (digits.length >= 3) ors.push(`phone_norm.ilike.%${digits}%`);
    if (/^\d+$/.test(q)) ors.push(`contact_id.eq.${q}`);
    query = query.or(ors.join(","));
  }
  if (stage) query = query.eq("lifecycle_stage", stage);
  const { data, count, error } = await query;
  if (error) throw new Error(error.message);
  const pages = Math.max(1, Math.ceil((count ?? 0) / PAGE));
  const link = (p: number) => `/contacts?${new URLSearchParams({ ...(q && { q }), ...(stage && { stage }), page: String(p) })}`;

  return (
    <>
      <PageTitle kicker="Contacts" title={`${int(count)} people`}>
        Customers and prospects live in the same table, told apart by lifecycle. Merged ids are hidden here; their history lives on the survivor.
      </PageTitle>
      <form className="mb-4 flex flex-wrap gap-2" action="/contacts">
        <input name="q" defaultValue={q} placeholder="Name, email, phone or contact id" className="min-w-64 flex-1 rounded-lg border border-line bg-paper px-3 py-2" />
        <select name="stage" defaultValue={stage} className="rounded-lg border border-line bg-paper px-3 py-2">
          <option value="">All stages</option>
          {["prospect", "customer", "repeat", "lapsed"].map((s) => <option key={s} value={s}>{s}</option>)}
        </select>
        <button className="rounded-lg bg-forest px-4 py-2 text-cream">Search</button>
      </form>
      <div className="overflow-x-auto rounded-xl border border-line bg-paper">
        <table className="w-full text-sm">
          <thead className="bg-cream text-left text-xs uppercase text-muted">
            <tr>
              <th className="px-3 py-2">ID</th><th className="px-3 py-2">Name</th><th className="px-3 py-2">Email</th>
              <th className="px-3 py-2">Phone</th><th className="px-3 py-2">Stage</th><th className="px-3 py-2">Consent</th>
              <th className="px-3 py-2 text-right">Orders</th><th className="px-3 py-2 text-right">Spend</th><th className="px-3 py-2">Sources</th>
            </tr>
          </thead>
          <tbody>
            {(data ?? []).map((c) => (
              <tr key={c.contact_id} className="border-t border-line hover:bg-cream/60">
                <td className="px-3 py-2 font-mono"><Link className="text-forest underline decoration-amber" href={`/contacts/${c.contact_id}`}>{c.contact_id}</Link></td>
                <td className="px-3 py-2">{[c.first_name, c.last_name].filter(Boolean).join(" ") || <span className="text-muted">no usable name</span>}</td>
                <td className="px-3 py-2">{c.email_norm ?? <span className="text-muted">—</span>}</td>
                <td className="px-3 py-2 whitespace-nowrap">{c.phone_norm ?? <span className="text-muted">—</span>}</td>
                <td className="px-3 py-2"><StageBadge stage={c.lifecycle_stage} /></td>
                <td className="px-3 py-2"><ConsentBadge email={c.consent_email} sms={c.consent_sms} /></td>
                <td className="num px-3 py-2">{c.purchases}</td>
                <td className="num px-3 py-2">{eur(c.total_spend_eur)}</td>
                <td className="px-3 py-2 text-xs text-muted">{(c.sources as string[]).map((s) => SOURCE_LABEL[s]).join(" · ")}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <div className="mt-4 flex items-center gap-3 text-sm">
        {page > 1 && <Link className="rounded border border-line bg-paper px-3 py-1" href={link(page - 1)}>← Previous</Link>}
        <span className="text-muted">Page {page} of {pages}</span>
        {page < pages && <Link className="rounded border border-line bg-paper px-3 py-1" href={link(page + 1)}>Next →</Link>}
      </div>
    </>
  );
}
