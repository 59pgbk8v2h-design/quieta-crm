import type { Metadata } from "next";
import Link from "next/link";
import "./globals.css";

export const metadata: Metadata = {
  title: "QUIETA Cosmetics · CRM",
  description: "Single source of truth for QUIETA Cosmetics customers and prospects (synthetic data, classroom project).",
};

const NAV = [
  ["/", "Overview"],
  ["/contacts", "Contacts"],
  ["/segments", "Segments"],
  ["/quality", "Data quality"],
  ["/model", "Identity rule & model"],
];

export default function RootLayout({ children }: { children: React.ReactNode }) {
  return (
    <html lang="en">
      <body className="min-h-screen">
        <header className="bg-forest text-cream">
          <div className="mx-auto flex max-w-6xl flex-wrap items-center gap-x-8 gap-y-2 px-5 py-4">
            <Link href="/" className="font-serif text-xl tracking-wide">
              QUIETA <span className="text-amber">Cosmetics</span> <span className="text-sm text-cream/60">CRM</span>
            </Link>
            <nav className="flex flex-wrap gap-x-5 gap-y-1 text-sm">
              {NAV.map(([href, label]) => (
                <Link key={href} href={href} className="text-cream/85 hover:text-amber">{label}</Link>
              ))}
            </nav>
          </div>
        </header>
        <main className="mx-auto max-w-6xl px-5 py-8">{children}</main>
        <footer className="mx-auto max-w-6xl px-5 pb-10 text-xs text-muted">
          Fictional brand · classroom project · every name, email and phone here is invented. Data frozen at 10 Dec 2026.
        </footer>
      </body>
    </html>
  );
}
