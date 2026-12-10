import { db } from "@/lib/supabase";
import { cleanCriteria } from "@/lib/criteria";

export const dynamic = "force-dynamic";

// CSV of the current segment with only what a campaign needs: id, first name, email, quiz result, refill date.
// No phone, no spend, no address: a campaign tool does not need them, so they do not leave the CRM.
export async function GET(req: Request) {
  const url = new URL(req.url);
  let criteria: unknown = {};
  try { criteria = JSON.parse(url.searchParams.get("criteria") ?? "{}"); } catch { /* empty rule */ }
  const { data, error } = await db().rpc("segment_export", { criteria: cleanCriteria(criteria) });
  if (error) return new Response(error.message, { status: 500 });
  const rows = (data ?? []) as Record<string, unknown>[];
  const cols = ["contact_id", "first_name", "email", "quiz_result", "next_refill_due"];
  const esc = (v: unknown) => { const s = v === null || v === undefined ? "" : String(v); return /[",\n]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s; };
  const csv = [cols.join(","), ...rows.map((r) => cols.map((c) => esc(r[c])).join(","))].join("\n") + "\n";
  const name = (url.searchParams.get("name") ?? "segment").replace(/[^a-z0-9-]+/gi, "-").toLowerCase();
  return new Response(csv, {
    headers: {
      "content-type": "text/csv; charset=utf-8",
      "content-disposition": `attachment; filename="quieta-${name}-${rows.length}.csv"`,
      "x-row-count": String(rows.length),
    },
  });
}
