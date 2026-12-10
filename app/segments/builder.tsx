"use client";
import { useEffect, useMemo, useState, useTransition } from "react";
import { useRouter } from "next/navigation";
import { countSegment, saveSegment } from "./actions";
import { describe, type Criteria } from "@/lib/criteria";

const STAGES = ["prospect", "customer", "repeat", "lapsed"];
const field = "w-full rounded-lg border border-line bg-white px-2 py-1.5 text-sm";

function NumberField({ label, value, onChange }: { label: string; value?: number; onChange: (v?: number) => void }) {
  return (
    <label className="block text-xs text-muted">{label}
      <input type="number" min={0} className={field} value={value ?? ""} onChange={(e) => onChange(e.target.value === "" ? undefined : Number(e.target.value))} />
    </label>
  );
}
function SelectField({ label, value, options, onChange }: { label: string; value?: string; options: [string, string][]; onChange: (v?: string) => void }) {
  return (
    <label className="block text-xs text-muted">{label}
      <select className={field} value={value ?? ""} onChange={(e) => onChange(e.target.value || undefined)}>
        <option value="">any</option>
        {options.map(([v, l]) => <option key={v} value={v}>{l}</option>)}
      </select>
    </label>
  );
}

export default function Builder({ initial, initialName }: { initial: Criteria; initialName?: string }) {
  const [c, setC] = useState<Criteria>(initial);
  const [res, setRes] = useState<{ audience: number; matching_before_consent: number } | null>(null);
  const [err, setErr] = useState<string | null>(null);
  const [name, setName] = useState(initialName ?? "");
  const [desc, setDesc] = useState("");
  const [saved, setSaved] = useState<string | null>(null);
  const [pending, start] = useTransition();
  const router = useRouter();
  const set = <K extends keyof Criteria>(k: K, v: Criteria[K]) => setC((p) => { const n = { ...p, [k]: v }; if (v === undefined || (Array.isArray(v) && !v.length)) delete n[k]; return n; });
  const key = JSON.stringify(c);

  // the count updates the moment the rule changes, before anybody exports anything
  useEffect(() => {
    const t = setTimeout(() => start(async () => {
      const r = await countSegment(JSON.parse(key));
      if ("error" in r) { setErr(r.error ?? "error"); setRes(null); } else { setErr(null); setRes(r); }
    }), 250);
    return () => clearTimeout(t);
  }, [key]);

  const exportHref = useMemo(() => `/api/export?${new URLSearchParams({ criteria: key, name: name || "segment" })}`, [key, name]);
  const products: [string, string][] = [["body_oil", "Body Oil or Ritual Kit"], ["night_balm", "Night Balm"], ["shower_oil", "Shower Oil"]];

  return (
    <div className="grid gap-4 lg:grid-cols-[1fr_320px]">
      <div className="rounded-xl border border-line bg-paper p-5">
        <div className="text-xs font-semibold uppercase text-muted">Lifecycle stage</div>
        <div className="mt-1 flex flex-wrap gap-2">
          {STAGES.map((s) => {
            const on = c.lifecycle?.includes(s);
            return (
              <button key={s} type="button" onClick={() => set("lifecycle", on ? c.lifecycle!.filter((x) => x !== s) : [...(c.lifecycle ?? []), s])}
                className={`rounded-full border px-3 py-1 text-sm ${on ? "border-forest bg-forest text-cream" : "border-line bg-white"}`}>{s}</button>
            );
          })}
        </div>
        <div className="mt-4 grid grid-cols-2 gap-3 md:grid-cols-4">
          <NumberField label="Spent at least (€)" value={c.min_spend} onChange={(v) => set("min_spend", v)} />
          <NumberField label="Spent at most (€)" value={c.max_spend} onChange={(v) => set("max_spend", v)} />
          <NumberField label="At least N purchases" value={c.min_purchases} onChange={(v) => set("min_purchases", v)} />
          <NumberField label="At most N purchases" value={c.max_purchases} onChange={(v) => set("max_purchases", v)} />
          <NumberField label="Last purchase ≥ days ago" value={c.min_days_since_purchase} onChange={(v) => set("min_days_since_purchase", v)} />
          <NumberField label="Last purchase ≤ days ago" value={c.max_days_since_purchase} onChange={(v) => set("max_days_since_purchase", v)} />
          <NumberField label="Last Body Oil ≥ days ago" value={c.min_days_since_body_oil} onChange={(v) => set("min_days_since_body_oil", v)} />
          <NumberField label="Last Body Oil ≤ days ago" value={c.max_days_since_body_oil} onChange={(v) => set("max_days_since_body_oil", v)} />
          <NumberField label="Value decile at least (1–10)" value={c.min_value_decile} onChange={(v) => set("min_value_decile", v)} />
          <SelectField label="Has bought" value={c.bought} options={products} onChange={(v) => set("bought", v)} />
          <SelectField label="Has never bought" value={c.not_bought} options={products} onChange={(v) => set("not_bought", v)} />
          <SelectField label="First came through" value={c.acquisition_source} options={[["web_orders", "Online shop"], ["quiz_signups", "Ritual Quiz"], ["popup_tickets", "Pop-up stall"]]} onChange={(v) => set("acquisition_source", v)} />
          <SelectField label="Quiz result" value={c.quiz_result} options={["Unplug", "Slow down", "Seal", "Scent"].map((q) => [q, q])} onChange={(v) => set("quiz_result", v)} />
          <label className="col-span-2 flex items-center gap-2 text-sm md:col-span-1">
            <input type="checkbox" checked={!!c.only_popup} onChange={(e) => set("only_popup", e.target.checked || undefined)} /> Bought only at a stall
          </label>
        </div>
        <div className="mt-4 rounded-lg bg-cream p-3 text-sm"><b>Rule:</b> {describe(c)}</div>
        <p className="mt-2 text-xs text-muted">There is no switch for consent. People without a usable email and a live opt-in are removed at the bottom of every query, in the database.</p>
      </div>

      <div className="space-y-4">
        <div className="rounded-xl bg-forest p-5 text-cream">
          <div className="text-xs font-semibold uppercase tracking-wide text-amber">Live audience</div>
          <div className="mt-1 font-serif text-5xl">{res ? res.audience : "…"}</div>
          {res && <div className="mt-1 text-sm text-cream/80">{res.matching_before_consent} match the rule · {res.matching_before_consent - res.audience} removed for no email or no consent</div>}
          {err && <div className="mt-2 text-sm text-amber">{err}</div>}
          {pending && <div className="mt-1 text-xs text-cream/60">counting…</div>}
          <a href={exportHref} className="mt-4 block rounded-lg bg-amber px-3 py-2 text-center font-semibold text-forest">Export CSV ({res?.audience ?? "…"} rows)</a>
          <p className="mt-2 text-xs text-cream/70">Columns: contact_id, first_name, email, quiz_result, next_refill_due. Nothing else leaves.</p>
        </div>
        <div className="rounded-xl border border-line bg-paper p-5">
          <div className="text-sm font-semibold">Save the rule (not the rows)</div>
          <input className={`${field} mt-2`} placeholder="Segment name" value={name} onChange={(e) => setName(e.target.value)} />
          <input className={`${field} mt-2`} placeholder="What it is for (optional)" value={desc} onChange={(e) => setDesc(e.target.value)} />
          <button disabled={pending} onClick={() => start(async () => {
            const r = await saveSegment(name, desc, c);
            if ("error" in r) setSaved(r.error ?? "error"); else { setSaved("Saved. Reopen it any day: the count is recomputed."); router.push(`/segments?open=${r.id}`); }
          })} className="mt-2 w-full rounded-lg bg-forest px-3 py-2 text-cream disabled:opacity-50">Save segment</button>
          {saved && <p className="mt-2 text-xs text-muted">{saved}</p>}
        </div>
      </div>
    </div>
  );
}
