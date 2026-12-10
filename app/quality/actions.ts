"use server";
import { revalidatePath } from "next/cache";
import { admin } from "@/lib/supabase";

/** Runs the resolution routine again. It is idempotent: with no new source rows it creates nothing. */
export async function rerunResolution() {
  const { error } = await admin().rpc("resolve_identities");
  if (error) throw new Error(error.message);
  revalidatePath("/", "layout");
}
