// Local check of the whole database in an in-memory Postgres (PGlite): builds the schema, loads the seed,
// runs resolution twice (must be idempotent) and compares the result with data/ground_truth.csv.
// Run:  node scripts/test_db.mjs
import { PGlite } from "@electric-sql/pglite";
import fs from "node:fs";

const db = new PGlite();
await db.exec("create role anon; create role authenticated; create role service_role;");
for (const f of ["01_schema", "02_normalise", "03_resolve", "04_views", "05_security", "06_seed", "07_segments", "08_write_api"]) {
  await db.exec(fs.readFileSync(`supabase/${f}.sql`, "utf8"));
}
const run1 = (await db.query("select resolve_identities() r")).rows[0].r;
const run2 = (await db.query("select resolve_identities() r")).rows[0].r;
console.log("RUN 1", JSON.stringify(run1, null, 1));
console.log("RUN 2 new links", run2.new_links_this_run, "merges", run2.merges_this_run, "contacts", run2.live_contacts);

// unit checks on normalisation
const checks = [
  ["norm_email(' Ana.Lopez+shop@Example.com ')", "ana.lopez@example.com"],
  ["norm_email('ana at example.com')", null],
  ["norm_phone('0034612345678')", "+34612345678"],
  ["norm_phone('+34 612 34 56 78')", "+34612345678"],
  ["norm_phone('612-345-678')", "+34612345678"],
  ["norm_phone('912345678')", null],
  ["norm_name('MARÍA  LÓPEZ ')", "maria lopez"],
  ["norm_name('612 345 678')", null],
  ["parse_source_ts('31/12/2025')::date::text", "2025-12-31"],
  ["parse_source_ts('2025-13-40')", null],
  ["to_char(parse_source_ts('2025-07-22 20:18') at time zone 'Europe/Madrid', 'YYYY-MM-DD HH24:MI')", "2025-07-22 20:18"],
];
for (const [expr, want] of checks) {
  const got = (await db.query(`select ${expr} v`)).rows[0].v;
  console.log(got === want ? "ok  " : "FAIL", expr, "->", got);
}

// ground truth comparison
const truth = fs.readFileSync("data/ground_truth.csv", "utf8").trim().split("\n").slice(1).map(l => l.split(","));
const links = (await db.query(`select l.source_name, l.source_row_id, live_contact(l.contact_id) cid from contact_source_link l`)).rows;
const key = (s, n) => `${s}#${n}`;
const linkMap = new Map(links.map(r => [key(r.source_name, Number(r.source_row_id)), Number(r.cid)]));
const personToContacts = new Map(), contactToPersons = new Map();
for (const [src, rowNum, , person] of truth) {
  const cid = linkMap.get(key(src, Number(rowNum)));
  if (cid === undefined) { console.log("UNLINKED", src, rowNum); continue; }
  if (!personToContacts.has(person)) personToContacts.set(person, new Set());
  personToContacts.get(person).add(cid);
  if (!contactToPersons.has(cid)) contactToPersons.set(cid, new Set());
  contactToPersons.get(cid).add(person);
}
const split = [...personToContacts.values()].filter(s => s.size > 1).length;
const wrongMerge = [...contactToPersons.values()].filter(s => s.size > 1).length;
console.log("\nGROUND TRUTH");
console.log("real people", personToContacts.size, "| live contacts", contactToPersons.size);
console.log("people split across >1 contact (missed matches):", split);
console.log("contacts holding >1 real person (wrong merges):", wrongMerge);
console.log((await db.query("select reason, status, count(*)::int n from review_queue group by 1,2 order by 1")).rows);
console.log((await db.query("select metric, value::int, denominator::int from data_quality order by ord")).rows);
console.log((await db.query("select lifecycle_stage, count(*)::int from contact_360 group by 1 order by 1")).rows);
for (const s of (await db.query("select name, criteria from segment order by segment_id")).rows) {
  const c = (await db.query("select segment_count($1) c", [s.criteria])).rows[0].c;
  const e = (await db.query("select count(*)::int n from segment_export($1)", [s.criteria])).rows[0].n;
  console.log("SEGMENT", s.name, c, "export rows", e);
}
const pOf = new Map(); for (const [person, set] of personToContacts) for (const c of set) pOf.set(c, pOf.get(c) || person);
const rq = (await db.query("select contact_id, candidate_contact_id from review_queue where reason='same_name_same_city'")).rows;
const trueQ = rq.filter(r => pOf.get(Number(r.contact_id)) === pOf.get(Number(r.candidate_contact_id))).length;
console.log(`pass 4 queue: ${rq.length} items, ${trueQ} really the same person, ${rq.length - trueQ} different people (why it is not automatic)`);
const leak = (await db.query("select count(*)::int n from segment_members('{}') where not consent_email or email_norm is null")).rows[0].n;
console.log("non-consented in any audience:", leak);

// ---- diagnostics: why each missed person is split
if (process.env.DIAG) {
  const rowsBy = new Map();
  for (const [src, rowNum, rid, person] of truth) { if (!rowsBy.has(person)) rowsBy.set(person, []); rowsBy.get(person).push([src, rowNum, rid]); }
  const cats = {};
  for (const [person, set] of personToContacts) {
    if (set.size < 2) continue;
    const srcs = [...new Set(rowsBy.get(person).map(r => r[0]))].sort().join("+");
    const methods = (await db.query(`select string_agg(distinct match_method, ',') m from contact_source_link where live_contact(contact_id) = any($1::bigint[])`, [[...set]])).rows[0].m;
    const k = srcs + " | " + methods; cats[k] = (cats[k] || 0) + 1;
  }
  console.log(cats);
  console.log((await db.query("select c.contact_id, c.first_name, c.name_norm, c.email_norm, c.created_by_rule from contact c where email_norm in (select email_norm from contact c2 join contact_source_link l on l.contact_id=c2.contact_id group by email_norm having count(distinct l.source_name)>=1) and contact_id in (select live_contact(contact_id) from contact_source_link where source_name='quiz_signups') limit 0")).rows);
}
