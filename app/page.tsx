import { db } from "@/lib/supabase";
import { Card, PageTitle, Stat, A } from "@/components/ui";
import { int, pct, METHOD_LABEL, SOURCE_LABEL } from "@/lib/format";

export const dynamic = "force-dynamic";

export default async function Overview() {
  const s = db();
  const [{ data: run }, { data: stages }, rowsWeb, rowsQuiz, rowsPop] = await Promise.all([
    s.from("resolution_run").select("ran_at, counts").order("run_id", { ascending: false }).limit(1).maybeSingle(),
    s.from("contact_360").select("lifecycle_stage"),
    s.from("src_web_orders").select("*", { count: "exact", head: true }),
    s.from("src_quiz_signups").select("*", { count: "exact", head: true }),
    s.from("src_popup_tickets").select("*", { count: "exact", head: true }),
  ]);
  const counts = (run?.counts ?? {}) as { links_by_method?: Record<string, number>; live_contacts?: number; source_rows?: number; merged_contacts?: number; review_open?: number };
  const by = counts.links_by_method ?? {};
  const rows = counts.source_rows ?? 0;
  const stageCount = (k: string) => (stages ?? []).filter((r) => r.lifecycle_stage === k).length;
  const sources = [
    ["web_orders", rowsWeb.count ?? 0, "order_id", "email, phone (72%), name, city"],
    ["quiz_signups", rowsQuiz.count ?? 0, "signup_id", "email, first name only — no phone"],
    ["popup_tickets", rowsPop.count ?? 0, "ticket_id", "name, mobile — no email at all"],
  ] as const;

  return (
    <>
      <PageTitle kicker="Why this CRM exists" title="One QUIETA customer, one record">
        <p className="mt-2 text-ink">
          QUIETA Cosmetics sells hemp-seed body care in three places that never talk to each other: the online shop, the
          Ritual Quiz on the website (where most people first leave an email) and a till at pop-up stalls in Madrid markets
          (where people leave a phone, never an email). The same woman can do the quiz in March, buy a Body Oil at a stall in
          May and reorder online in July, and today she is three strangers. Without one record per person QUIETA cannot
          tell who needs a refill, cannot count real customers (it has <b>{int(rows)}</b> source rows but far fewer
          people), and, worst of all, cannot know who it is allowed to email: an unsubscribe in the quiz does not reach the
          shop list. This CRM mints one identifier per person, resolves every source row onto it with a written rule, and
          only lets consented people into any audience.
        </p>
      </PageTitle>

      <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
        <Stat label="Source rows" value={int(rows)} sub="as they arrived, untouched" />
        <Stat label="People (live contacts)" value={int(counts.live_contacts)} sub={`${pct(counts.live_contacts ?? 0, rows)} of source rows`} />
        <Stat label="Merged after the fact" value={int(counts.merged_contacts)} sub="dead ids kept, pointing at the survivor" />
        <Stat label="Waiting for a human" value={int(counts.review_open)} sub={<A href="/quality">review queue</A>} />
      </div>

      <div className="mt-6 grid gap-4 lg:grid-cols-2">
        <Card>
          <h2 className="text-xl">Where each source row went</h2>
          <p className="mt-1 text-sm text-muted">Last resolution run{run?.ran_at ? ` · ${new Date(run.ran_at).toLocaleString("en-GB", { timeZone: "Europe/Madrid" })}` : ""}. Every row has exactly one link.</p>
          <table className="mt-3 w-full text-sm">
            <tbody>
              {Object.keys(METHOD_LABEL).map((k) => (
                <tr key={k} className="border-t border-line">
                  <td className="py-1.5">{METHOD_LABEL[k]}</td>
                  <td className="num">{int(by[k] ?? 0)}</td>
                  <td className="num w-16 text-muted">{pct(by[k] ?? 0, rows)}</td>
                </tr>
              ))}
              <tr className="border-t-2 border-forest font-semibold">
                <td className="py-1.5">Total source rows</td>
                <td className="num">{int(Object.values(by).reduce((a, b) => a + b, 0))}</td>
                <td className="num text-muted">100%</td>
              </tr>
            </tbody>
          </table>
          <p className="mt-3 text-sm"><A href="/model">How the rule works</A></p>
        </Card>
        <Card>
          <h2 className="text-xl">Lifecycle today</h2>
          <p className="mt-1 text-sm text-muted">Computed from purchases, never typed in. Lapsed = no purchase in 180 days.</p>
          <div className="mt-3 grid grid-cols-2 gap-3">
            {["prospect", "customer", "repeat", "lapsed"].map((k) => (
              <div key={k} className="rounded-lg border border-line p-3">
                <div className="text-xs font-semibold uppercase text-muted">{k}</div>
                <div className="font-serif text-2xl text-forest">{int(stageCount(k))}</div>
              </div>
            ))}
          </div>
          <h3 className="mt-5 text-base">Sources</h3>
          <table className="mt-1 w-full text-sm">
            <tbody>
              {sources.map(([k, n, id, carries]) => (
                <tr key={k} className="border-t border-line">
                  <td className="py-1.5 font-semibold">{SOURCE_LABEL[k]}</td>
                  <td className="num">{int(n)} rows</td>
                  <td className="pl-3 text-muted">own id <code>{id}</code> · {carries}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </Card>
      </div>
    </>
  );
}
