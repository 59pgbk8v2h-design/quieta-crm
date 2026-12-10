import "server-only";
import { createClient } from "@supabase/supabase-js";

// Accepts the names set by hand (see README) and the names the Supabase <-> Vercel integration sets.
const url = process.env.NEXT_PUBLIC_SUPABASE_URL ?? process.env.SUPABASE_URL;
const anon = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY ?? process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY ?? process.env.SUPABASE_ANON_KEY;
const service = process.env.SUPABASE_SERVICE_ROLE_KEY ?? process.env.SUPABASE_SECRET_KEY;

/** Read-only client. Row Level Security allows SELECT only. */
export function db() {
  if (!url || !anon) throw new Error("Supabase is not configured: set NEXT_PUBLIC_SUPABASE_URL and NEXT_PUBLIC_SUPABASE_ANON_KEY.");
  return createClient(url, anon, { auth: { persistSession: false } });
}

/** Write client. Server code only: the service role key must never reach the browser. */
export function admin() {
  if (!url || !service) throw new Error("SUPABASE_SERVICE_ROLE_KEY is not set on the server.");
  return createClient(url, service, { auth: { persistSession: false } });
}
