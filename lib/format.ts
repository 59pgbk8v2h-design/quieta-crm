export const eur = (n: number | string | null | undefined) =>
  n === null || n === undefined ? "—" : `€${Number(n).toLocaleString("en-GB", { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;

export const int = (n: number | string | null | undefined) =>
  n === null || n === undefined ? "—" : Number(n).toLocaleString("en-GB");

export const pct = (part: number, whole: number) => (whole ? `${((100 * part) / whole).toFixed(1)}%` : "—");

export const day = (d: string | null | undefined) =>
  d ? new Date(d).toLocaleDateString("en-GB", { day: "2-digit", month: "short", year: "numeric", timeZone: "Europe/Madrid" }) : "—";

export const SOURCE_LABEL: Record<string, string> = {
  web_orders: "Online shop",
  quiz_signups: "Ritual Quiz",
  popup_tickets: "Pop-up stall till",
};

export const METHOD_LABEL: Record<string, string> = {
  pass1_email: "Pass 1 · same email",
  pass2_phone: "Pass 2 · same phone (no email)",
  pass3_phone_merge: "Pass 3 · merged: same phone, other email",
  pass4_name_city_review: "Pass 4 · name + city, sent to review",
  pass5_new: "Pass 5 · matched nobody",
  exact_duplicate: "Exact duplicate row",
};
