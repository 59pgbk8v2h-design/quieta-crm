import Link from "next/link";
import { db } from "@/lib/supabase";
import { Card, PageTitle } from "@/components/ui";
import { cleanCriteria, describe } from "@/lib/criteria";
import Builder from "./builder";

export const dynamic = "force-dynamic";

export default async function Segments({ searchParams }: { searchParams: Promise<{ open?: string }> }) {
  const { open } = await searchParams;
  const s = db();
  const { data: saved } = await s.from("segment").select("segment_id, name, description, criteria, activation, created_at").order("segment_id");
  const withCounts = await Promise.all((saved ?? []).map(async (g) => {
    const { data } = await s.rpc("segment_count", { criteria: g.criteria });
    return { ...g, count: (data as { audience: number } | null)?.audience ?? 0 };
  }));
  const opened = withCounts.find((g) => String(g.segment_id) === open);

  return (
    <>
      <PageTitle kicker="Segments" title="Audiences as rules, with a live count">
        A saved segment stores its definition as JSON, never a list of people. Reopen it next week and the count will be different, because the customers are.
      </PageTitle>

      <h2 className="mb-2 text-xl">Saved segments</h2>
      <div className="mb-8 grid gap-3 md:grid-cols-3">
        {withCounts.map((g) => (
          <Link key={g.segment_id} href={`/segments?open=${g.segment_id}`} className={`rounded-xl border p-4 hover:border-bronze ${String(g.segment_id) === open ? "border-forest bg-white" : "border-line bg-paper"}`}>
            <div className="flex items-baseline justify-between gap-2">
              <div className="font-serif text-lg text-forest">{g.name}</div>
              <div className="font-serif text-2xl text-bronze">{g.count}</div>
            </div>
            {g.activation && <div className="text-xs font-semibold text-olive">{g.activation}</div>}
            <p className="mt-1 text-sm text-muted">{g.description}</p>
            <p className="mt-2 text-xs text-ink/70">{describe(cleanCriteria(g.criteria))}</p>
          </Link>
        ))}
      </div>

      <h2 className="mb-2 text-xl">{opened ? `Editing: ${opened.name}` : "Build a segment"}</h2>
      <Builder key={open ?? "new"} initial={cleanCriteria(opened?.criteria ?? {})} initialName={opened ? `${opened.name} (copy)` : ""} />

      <Card className="mt-8">
        <h2 className="text-xl">Journey trigger · Body Oil refill</h2>
        <p className="mt-1 text-sm text-muted">Specified, not sent. The CRM produces the audience every day; a campaign tool would send it.</p>
        <dl className="mt-3 grid gap-x-6 gap-y-3 text-sm md:grid-cols-2">
          <div><dt className="font-semibold">Event that starts it</dt><dd>Day 50 after a contact’s latest purchase of Slow Body Oil 100 ml or the Ritual Kit (a 100 ml bottle lasts about 60 evenings). Checked once a day against <code>contact_360.days_since_body_oil = 50</code>.</dd></div>
          <div><dt className="font-semibold">Who enters</dt><dd>Live contacts with a usable email and a current email opt-in (the database floor every audience has).</dd></div>
          <div><dt className="font-semibold">Who is excluded</dt><dd>Anyone who bought Body Oil or a Kit again in those 50 days (the clock resets); anyone with any purchase in the last 14 days; contacts with an open “shared email” review (we are not sure who we would be writing to); anyone who has received this reminder in the last 90 days.</dd></div>
          <div><dt className="font-semibold">What they get</dt><dd>Email 1 on day 50: “Your Body Oil is running low”, one link to reorder, Refill Club −15% shown once. Email 2 on day 60 only if no purchase. Stop on purchase or on day 75.</dd></div>
          <div><dt className="font-semibold">Control group</dt><dd>10% of entrants held out at random but fixed per person (<code>contact_id % 10 = 0</code>), so the same person is always in or out. They get nothing.</dd></div>
          <div><dt className="font-semibold">How we would know it worked</dt><dd>Body Oil repurchase rate within 30 days of entry, treated vs. control, and revenue per entrant. Success = treated rate at least 5 points above control after 8 weeks; unsubscribe rate under 0.5% per send.</dd></div>
        </dl>
      </Card>
    </>
  );
}
