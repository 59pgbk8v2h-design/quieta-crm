import Link from "next/link";
import type { ReactNode } from "react";

export function Card({ children, className = "" }: { children: ReactNode; className?: string }) {
  return <section className={`rounded-xl border border-line bg-paper p-5 ${className}`}>{children}</section>;
}

export function Stat({ label, value, sub }: { label: string; value: ReactNode; sub?: ReactNode }) {
  return (
    <div className="rounded-xl border border-line bg-paper p-4">
      <div className="text-xs font-semibold uppercase tracking-wide text-muted">{label}</div>
      <div className="mt-1 font-serif text-3xl text-forest">{value}</div>
      {sub && <div className="mt-1 text-sm text-muted">{sub}</div>}
    </div>
  );
}

const STAGE: Record<string, string> = {
  prospect: "bg-cream text-forest border-line",
  customer: "bg-olive/15 text-olive border-olive/40",
  repeat: "bg-forest text-cream border-forest",
  lapsed: "bg-terra/10 text-terra border-terra/40",
};
export function StageBadge({ stage }: { stage: string }) {
  return <span className={`inline-block rounded-full border px-2 py-0.5 text-xs font-semibold ${STAGE[stage] ?? ""}`}>{stage}</span>;
}

export function ConsentBadge({ email, sms }: { email: boolean; sms?: boolean }) {
  return (
    <span className="inline-flex gap-1">
      <span className={`rounded-full border px-2 py-0.5 text-xs font-semibold ${email ? "border-olive/50 bg-olive/15 text-olive" : "border-terra/40 bg-terra/10 text-terra"}`}>
        {email ? "✓ email" : "✗ email"}
      </span>
      {sms !== undefined && (
        <span className={`rounded-full border px-2 py-0.5 text-xs font-semibold ${sms ? "border-olive/50 bg-olive/15 text-olive" : "border-line bg-cream text-muted"}`}>
          {sms ? "✓ sms" : "✗ sms"}
        </span>
      )}
    </span>
  );
}

export function PageTitle({ kicker, title, children }: { kicker: string; title: string; children?: ReactNode }) {
  return (
    <header className="mb-6">
      <div className="text-xs font-bold uppercase tracking-[0.2em] text-bronze">{kicker}</div>
      <h1 className="mt-1 text-3xl">{title}</h1>
      {children && <div className="mt-2 max-w-3xl text-muted">{children}</div>}
    </header>
  );
}

export function A({ href, children }: { href: string; children: ReactNode }) {
  return <Link href={href} className="text-forest underline decoration-amber decoration-2 underline-offset-2 hover:text-bronze">{children}</Link>;
}
