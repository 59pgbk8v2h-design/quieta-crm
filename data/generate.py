"""
Synthetic data generator for the QUIETA Cosmetics CRM.

Everything here is invented: names are combined at random from common Spanish
first names and surnames, emails use the reserved domain example.com/.net/.org
style placeholders, phones are random 6xx/7xx numbers. No real person.

Writes three source files exactly as each system would export them, plus
ground_truth.csv (which real person each row belongs to) and defects.md (the
defects injected on purpose, with counts). The ground truth is never loaded
into the CRM: it is only used to check the resolution routine.

Run:  python3 data/generate.py
"""
import csv
import random
import unicodedata
from datetime import date, datetime, timedelta
from pathlib import Path

random.seed(1942)
OUT = Path(__file__).parent
TODAY = date(2026, 12, 10)

FIRST = ["María", "Lucía", "Paula", "Carmen", "Elena", "Sofía", "Laura", "Marta", "Irene", "Alba",
         "Nerea", "Claudia", "Julia", "Andrea", "Sara", "Cristina", "Raquel", "Beatriz", "Noelia",
         "Inés", "Ainhoa", "Blanca", "Victoria", "Miriam", "Patricia", "Rocío", "Natalia", "Silvia",
         "Javier", "Pablo", "Daniel", "Álvaro", "Hugo", "Adrián", "Diego", "Sergio", "Jorge", "Iván",
         "Rubén", "Óscar", "Mario", "Andrés", "Tomás", "Gonzalo", "Marcos", "Íñigo"]
LAST = ["García", "Fernández", "González", "Rodríguez", "López", "Martínez", "Sánchez", "Pérez",
        "Gómez", "Martín", "Jiménez", "Ruiz", "Hernández", "Díaz", "Moreno", "Muñoz", "Álvarez",
        "Romero", "Alonso", "Gutiérrez", "Navarro", "Torres", "Domínguez", "Vázquez", "Ramos",
        "Gil", "Ramírez", "Serrano", "Blanco", "Molina", "Morales", "Suárez", "Ortega", "Delgado",
        "Castro", "Ortiz", "Rubio", "Marín", "Sanz", "Núñez", "Iglesias", "Medina", "Garrido",
        "Cortés", "Castillo", "Santos", "Lozano", "Guerrero", "Cano", "Prieto", "Méndez", "Cruz"]
DOMAINS = ["example.com", "example.net", "example.org", "mail.example", "correo.example"]
CITIES = ["Madrid"] * 12 + ["Barcelona", "Valencia", "Sevilla", "Bilbao", "Zaragoza", "Málaga",
                            "Alcalá de Henares", "Getafe", "Pozuelo de Alarcón", "Valladolid"]
PRODUCTS = {  # name: price
    "Unplug Shower Oil 200 ml": 19.0,
    "Slow Body Oil 100 ml": 34.0,
    "Night Balm 50 ml": 28.0,
    "Off-Switch Mist 50 ml": 16.0,
    "Ritual Kit": 69.0,
}
PRODUCT_WEIGHTS = [22, 30, 18, 10, 20]
MARKETS = ["Mercado de Motores", "Mercado de San Fernando", "Pop-up Malasaña", "Feria Navideña Matadero"]
QUIZ = ["Unplug", "Slow down", "Seal", "Scent"]
UTM = ["instagram", "tiktok", "google", "newsletter", "referral", "direct"]


def strip_accents(s):
    return "".join(c for c in unicodedata.normalize("NFD", s) if unicodedata.category(c) != "Mn")


def rand_date(start, end):
    return start + timedelta(days=random.randint(0, (end - start).days))


def rand_phone():
    return random.choice("67") + "".join(random.choice("0123456789") for _ in range(8))


def fmt_phone(p, style=None):
    style = style or random.choice(["plain", "spaced", "plus", "0034", "dashed"])
    if style == "plain":
        return p
    if style == "spaced":
        return f"{p[:3]} {p[3:6]} {p[6:]}"
    if style == "plus":
        return f"+34 {p[:3]} {p[3:5]} {p[5:7]} {p[7:]}"
    if style == "0034":
        return "0034" + p
    return f"{p[:3]}-{p[3:6]}-{p[6:]}"


def make_email(first, last, n):
    base = strip_accents(f"{first}.{last}").lower().replace(" ", "")
    return f"{base}{n if n else ''}@{random.choice(DOMAINS)}"


def messy_email(e):
    r = random.random()
    if r < 0.15:
        return e.upper()
    if r < 0.30:
        return e.capitalize()
    if r < 0.42:
        return e + " "
    if r < 0.50:
        return " " + e
    return e


def messy_name(full):
    r = random.random()
    if r < 0.15:
        return full.upper()
    if r < 0.30:
        return strip_accents(full)
    if r < 0.38:
        return full.lower()
    if r < 0.45:
        return full.replace(" ", "  ", 1)
    return full


# ---------------------------------------------------------------- people
people = []
used = set()
for pid in range(1, 461):
    while True:
        f, l = random.choice(FIRST), random.choice(LAST)
        if (f, l) not in used or random.random() < 0.02:
            break
    used.add((f, l))
    n = random.choice([0, 0, 0, random.randint(1, 99)])
    people.append({
        "pid": pid, "first": f, "last": l, "email": make_email(f, l, n), "phone": rand_phone(),
        "city": random.choice(CITIES), "quiz": random.choice(QUIZ),
    })

# make emails unique
seen = set()
for p in people:
    while p["email"] in seen:
        p["email"] = make_email(p["first"], p["last"], random.randint(100, 999))
    seen.add(p["email"])

random.shuffle(people)
# Roles: which systems each person appears in
roles = {}
idx = 0
def take(k, role):
    global idx
    for p in people[idx: idx + k]:
        roles[p["pid"]] = role
    idx += k

take(150, {"quiz"})                    # prospects: did the quiz, never bought
take(95, {"web"})                      # online-only buyers
take(75, {"quiz", "web"})              # quiz then bought online
take(60, {"popup"})                    # met us only at a market stall
take(30, {"web", "popup"})             # online + stall (linked by phone)
take(20, {"quiz", "web", "popup"})     # all three
take(30, {"quiz", "popup"})            # quiz + stall, no online order (no phone in quiz -> cannot link)
people_by_pid = {p["pid"]: p for p in people}

defects = {}
def count(k, n=1):
    defects[k] = defects.get(k, 0) + n

web_rows, quiz_rows, popup_rows, truth = [], [], [], []

# --------------------------------------------------- defect pools (chosen up front)
web_people = [p for p in people if "web" in roles[p["pid"]]]
popup_people = [p for p in people if "popup" in roles[p["pid"]]]
quiz_people = [p for p in people if "quiz" in roles[p["pid"]]]

two_email_people = set(p["pid"] for p in random.sample(web_people, 12))            # same phone, 2 emails
plus_tag_people = set(p["pid"] for p in random.sample(web_people, 6))              # name+shop@
for p in people:
    if p["pid"] in two_email_people:
        p["email2"] = make_email(p["first"], p["last"], random.randint(1000, 9999)).replace("@", ".work@")

# Households: a second, different person who shares an existing email (family address)
household_hosts = random.sample([p for p in quiz_people if "web" in roles[p["pid"]]], 5)

# People who used a different phone at the stall than online, but same name + city=Madrid
# (true matches that only name+city could find) -> should land in the review queue
alt_phone_people = set(p["pid"] for p in random.sample(
    [p for p in people if roles[p["pid"]] >= {"web", "popup"}], 8))
for p in people:
    if p["pid"] in alt_phone_people:
        p["city"] = "Madrid"
        p["phone_alt"] = rand_phone()

# ------------------------------------------------------------- quiz signups
sid = 5000
for p in quiz_people:
    sid += 1
    d = rand_date(date(2024, 3, 1), date(2026, 11, 30))
    optin = random.random() < 0.68
    unsub = ""
    if optin and random.random() < 0.08:
        unsub = rand_date(d + timedelta(days=20), TODAY).isoformat() if d + timedelta(days=20) < TODAY else ""
        if unsub:
            count("quiz signups that later unsubscribed (must be suppressed)")
    p["quiz_date"] = d
    row = {"signup_id": f"Q-{sid}", "first_name": p["first"], "email": messy_email(p["email"]),
           "quiz_result": p["quiz"], "newsletter_optin": "yes" if optin else "no",
           "signed_up_on": d.isoformat(), "utm_source": random.choice(UTM), "unsubscribed_on": unsub}
    if p["pid"] in plus_tag_people:
        pass
    quiz_rows.append((row, p["pid"]))

# household members: different person, same email as host
for host in household_hosts:
    sid += 1
    other_first = random.choice([f for f in FIRST if f != host["first"]])
    pid = 1000 + host["pid"]
    people_by_pid[pid] = {"pid": pid, "first": other_first, "last": host["last"], "email": host["email"],
                          "phone": None, "city": host["city"], "quiz": random.choice(QUIZ)}
    roles[pid] = {"quiz"}
    d = rand_date(date(2025, 1, 1), date(2026, 11, 30))
    quiz_rows.append(({"signup_id": f"Q-{sid}", "first_name": other_first, "email": host["email"],
                       "quiz_result": random.choice(QUIZ), "newsletter_optin": "yes",
                       "signed_up_on": d.isoformat(), "utm_source": "referral", "unsubscribed_on": ""}, pid))
    count("household emails: two different people share one address (quiz)")

# ------------------------------------------------------------- web orders
oid = 10000
for p in web_people:
    n_orders = random.choices([1, 2, 3, 4, 5, 6], [40, 26, 15, 9, 6, 4])[0]
    start = p.get("quiz_date", date(2024, 9, 1))
    start = max(start, date(2024, 9, 1))
    dates = sorted(rand_date(start, TODAY - timedelta(days=1)) for _ in range(n_orders))
    phone_style = random.choice(["plain", "spaced", "plus", "0034", "dashed"])
    has_phone = random.random() < 0.72 or p["pid"] in two_email_people
    accepts = random.random() < 0.5
    for i, d in enumerate(dates):
        oid += random.randint(1, 4)
        prod = random.choices(list(PRODUCTS), PRODUCT_WEIGHTS)[0]
        qty = 1 if random.random() < 0.85 else 2
        email = p["email"]
        if p["pid"] in two_email_people and i >= len(dates) // 2 and len(dates) > 1:
            email = p["email2"]
        elif p["pid"] in two_email_people and len(dates) == 1:
            email = p["email2"]
        if p["pid"] in plus_tag_people and i == len(dates) - 1:
            local, dom = email.split("@")
            email = f"{local}+shop@{dom}"
        t = datetime(d.year, d.month, d.day, random.randint(8, 23), random.randint(0, 59))
        web_rows.append(({
            "order_id": f"W-{oid}", "customer_name": messy_name(f"{p['first']} {p['last']}"),
            "email": messy_email(email), "phone": fmt_phone(p["phone"], phone_style) if has_phone else "",
            "ordered_at": t.strftime("%Y-%m-%d %H:%M"), "product": prod, "qty": qty,
            "amount_eur": f"{PRODUCTS[prod] * qty:.2f}", "shipping_city": p["city"],
            "accepts_marketing": "true" if accepts else "false",
            "sms_optin": "true" if (has_phone and random.random() < 0.25) else "false"}, p["pid"]))
count("people who used two different emails with the same phone (web)", len(two_email_people))
count("people who used a +tag email variant on one order (name+shop@)", len(plus_tag_people))
# the second email of a two-email person: make sure their 1-order case still has both emails
for p in web_people:
    if p["pid"] in two_email_people:
        emails = {r["email"].strip().lower().replace("+shop", "") for r, pid in web_rows if pid == p["pid"]}
        if len(emails) < 2:
            r0 = next(r for r, pid in web_rows if pid == p["pid"])
            oid += 3
            d = datetime.strptime(r0["ordered_at"], "%Y-%m-%d %H:%M") - timedelta(days=40)
            web_rows.append(({**r0, "order_id": f"W-{oid}", "email": p["email"],
                              "ordered_at": d.strftime("%Y-%m-%d %H:%M")}, p["pid"]))

# 25 web rows with an empty email (guest checkout by phone); keep phone so they can match
cands = [i for i, (r, pid) in enumerate(web_rows) if r["phone"] and pid not in two_email_people]
for i in random.sample(cands, 25):
    web_rows[i][0]["email"] = ""
count("web orders with an empty email (phone present)", 25)

# 4 web rows with a malformed email
cands = [i for i, (r, pid) in enumerate(web_rows) if r["email"] and "@" in r["email"]]
for i in random.sample(cands, 4):
    web_rows[i][0]["email"] = web_rows[i][0]["email"].replace("@", " at ")
count("web orders with a malformed email ('name at domain')", 4)

# ------------------------------------------------------------- pop-up tickets
tid = 700
for p in popup_people:
    n = random.choices([1, 2, 3], [70, 22, 8])[0]
    stamp = f"QC-{random.randint(1000, 9999)}" if random.random() < 0.5 else ""
    phone = p.get("phone_alt", p["phone"])
    style = random.choice(["plain", "spaced", "plus", "dashed"])
    for _ in range(n):
        tid += 1
        d = rand_date(date(2025, 3, 1), date(2026, 12, 7))
        prod = random.choices(list(PRODUCTS), PRODUCT_WEIGHTS)[0]
        popup_rows.append(({
            "ticket_id": f"T-{tid}", "customer_name": messy_name(f"{p['first']} {p['last']}"),
            "mobile": fmt_phone(phone, style), "sold_at": d.strftime("%d/%m/%Y"),
            "market": random.choice(MARKETS), "product": prod, "amount_eur": f"{PRODUCTS[prod]:.2f}",
            "stamp_card": stamp}, p["pid"]))
count("people who gave a different phone at the stall than online, same name (true matches only name+city can see)",
      len(alt_phone_people))

# 8 stall rows with the phone typed into the name field (mobile empty)
cands = [i for i, (r, pid) in enumerate(popup_rows) if pid not in alt_phone_people]
for i in random.sample(cands, 8):
    r = popup_rows[i][0]
    r["customer_name"], r["mobile"] = r["mobile"], ""
count("stall tickets with the phone typed into the name field", 8)

# 4 stall-only strangers who share name + Madrid with an online buyer (false name matches)
madrid_web = [p for p in web_people if p["city"] == "Madrid" and p["pid"] not in alt_phone_people]
for host in random.sample(madrid_web, 4):
    pid = 2000 + host["pid"]
    people_by_pid[pid] = {"pid": pid, "first": host["first"], "last": host["last"], "email": None,
                          "phone": rand_phone(), "city": "Madrid"}
    roles[pid] = {"popup"}
    tid += 1
    popup_rows.append(({
        "ticket_id": f"T-{tid}", "customer_name": f"{host['first']} {host['last']}",
        "mobile": fmt_phone(people_by_pid[pid]["phone"]), "sold_at": rand_date(date(2025, 3, 1), date(2026, 12, 7)).strftime("%d/%m/%Y"),
        "market": random.choice(MARKETS), "product": "Night Balm 50 ml", "amount_eur": "28.00", "stamp_card": ""}, pid))
count("different people with the same name as an online buyer in Madrid (false name matches)", 4)

# ------------------------------------------------------------- exact duplicates
for rows, label, k in [(web_rows, "web", 9), (popup_rows, "stall", 6)]:
    for i in random.sample(range(len(rows)), k):
        rows.append((dict(rows[i][0]), rows[i][1]))
    count(f"exact duplicate rows ({label} export ran twice)", k)

# ------------------------------------------------------------- write
random.shuffle(web_rows)
random.shuffle(popup_rows)

def write(name, rows, fields, src):
    with open(OUT / name, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()
        for i, (r, pid) in enumerate(rows, 1):
            w.writerow(r)
            truth.append({"source": src, "row_number": i, "source_record_id": list(r.values())[0], "person": pid})

write("web_orders.csv", web_rows, ["order_id", "customer_name", "email", "phone", "ordered_at", "product", "qty",
                                   "amount_eur", "shipping_city", "accepts_marketing", "sms_optin"], "web_orders")
write("quiz_signups.csv", quiz_rows, ["signup_id", "first_name", "email", "quiz_result", "newsletter_optin",
                                      "signed_up_on", "utm_source", "unsubscribed_on"], "quiz_signups")
write("popup_tickets.csv", popup_rows, ["ticket_id", "customer_name", "mobile", "sold_at", "market", "product",
                                        "amount_eur", "stamp_card"], "popup_tickets")
with open(OUT / "ground_truth.csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=["source", "row_number", "source_record_id", "person"])
    w.writeheader()
    w.writerows(truth)

persons = {t["person"] for t in truth}
multi = sum(1 for pid in persons if len({t["source"] for t in truth if t["person"] == pid}) > 1)
with open(OUT / "defects.md", "w") as f:
    f.write("# Injected defects (ground truth)\n\nGenerated by `data/generate.py` with seed 1942.\n\n")
    f.write(f"- Source rows: web_orders {len(web_rows)}, quiz_signups {len(quiz_rows)}, popup_tickets {len(popup_rows)} "
            f"(total {len(web_rows) + len(quiz_rows) + len(popup_rows)})\n")
    f.write(f"- Real (invented) people behind them: **{len(persons)}**\n")
    f.write(f"- People who appear in more than one source: **{multi}**\n")
    f.write("- Always present: mixed-case emails, leading/trailing spaces, names in CAPITALS, without accents or "
            "with double spaces, five phone formats (612345678, 612 345 678, +34 612 34 56 78, 0034612345678, 612-345-678), "
            "dates as yyyy-mm-dd HH:MM (web), yyyy-mm-dd (quiz) and dd/mm/yyyy (stall).\n\n")
    f.write("| Defect | Count |\n|---|---|\n")
    for k, v in defects.items():
        f.write(f"| {k} | {v} |\n")
    f.write("\nNote: the quiz has no phone, so the 30 people who did the quiz and bought only at a stall "
            "cannot be linked by any rule. That is a known, expected miss.\n")
print(open(OUT / "defects.md").read())
