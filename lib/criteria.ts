export type Criteria = {
  lifecycle?: string[];
  min_spend?: number; max_spend?: number;
  min_purchases?: number; max_purchases?: number;
  min_days_since_purchase?: number; max_days_since_purchase?: number;
  min_days_since_body_oil?: number; max_days_since_body_oil?: number;
  min_value_decile?: number;
  bought?: string; not_bought?: string;
  acquisition_source?: string; quiz_result?: string;
  only_popup?: boolean;
};

const NUM = ["min_spend", "max_spend", "min_purchases", "max_purchases", "min_days_since_purchase", "max_days_since_purchase",
  "min_days_since_body_oil", "max_days_since_body_oil", "min_value_decile"] as const;
const TXT: Record<string, string[]> = {
  bought: ["body_oil", "night_balm", "shower_oil"],
  not_bought: ["body_oil", "night_balm", "shower_oil"],
  acquisition_source: ["web_orders", "quiz_signups", "popup_tickets"],
  quiz_result: ["Unplug", "Slow down", "Seal", "Scent"],
};

/** Keeps only known keys with valid values. There is deliberately no key that turns the consent filter off. */
export function cleanCriteria(input: unknown): Criteria {
  const c = (input ?? {}) as Record<string, unknown>;
  const out: Criteria = {};
  const stages = Array.isArray(c.lifecycle) ? c.lifecycle.filter((s) => ["prospect", "customer", "repeat", "lapsed"].includes(String(s))) : [];
  if (stages.length) out.lifecycle = stages.map(String);
  for (const k of NUM) {
    const v = c[k];
    if (v !== undefined && v !== null && v !== "" && Number.isFinite(Number(v))) out[k] = Number(v);
  }
  for (const [k, allowed] of Object.entries(TXT)) {
    const v = c[k];
    if (typeof v === "string" && allowed.includes(v)) (out as Record<string, unknown>)[k] = v;
  }
  if (c.only_popup === true) out.only_popup = true;
  return out;
}

export function describe(c: Criteria): string {
  const p: string[] = [];
  if (c.lifecycle?.length) p.push(`stage is ${c.lifecycle.join(" or ")}`);
  if (c.min_spend !== undefined) p.push(`spent ≥ €${c.min_spend}`);
  if (c.max_spend !== undefined) p.push(`spent ≤ €${c.max_spend}`);
  if (c.min_purchases !== undefined) p.push(`≥ ${c.min_purchases} purchases`);
  if (c.max_purchases !== undefined) p.push(`≤ ${c.max_purchases} purchases`);
  if (c.min_days_since_purchase !== undefined) p.push(`last purchase ≥ ${c.min_days_since_purchase} days ago`);
  if (c.max_days_since_purchase !== undefined) p.push(`last purchase ≤ ${c.max_days_since_purchase} days ago`);
  if (c.min_days_since_body_oil !== undefined) p.push(`last Body Oil ≥ ${c.min_days_since_body_oil} days ago`);
  if (c.max_days_since_body_oil !== undefined) p.push(`last Body Oil ≤ ${c.max_days_since_body_oil} days ago`);
  if (c.min_value_decile !== undefined) p.push(`value decile ≥ ${c.min_value_decile}`);
  if (c.bought) p.push(`bought ${c.bought.replace("_", " ")}`);
  if (c.not_bought) p.push(`never bought ${c.not_bought.replace("_", " ")}`);
  if (c.acquisition_source) p.push(`first came through ${c.acquisition_source}`);
  if (c.quiz_result) p.push(`quiz result ${c.quiz_result}`);
  if (c.only_popup) p.push("bought only at a stall");
  p.push("has a usable email and email consent (always)");
  return p.join(" · ");
}
