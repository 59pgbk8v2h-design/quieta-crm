"use server";
import { revalidatePath } from "next/cache";
import { db } from "@/lib/supabase";
import { cleanCriteria, type Criteria } from "@/lib/criteria";

export async function countSegment(criteria: Criteria) {
  const { data, error } = await db().rpc("segment_count", { criteria: cleanCriteria(criteria) });
  if (error) return { error: error.message };
  return data as { audience: number; matching_before_consent: number };
}

export async function saveSegment(name: string, description: string, criteria: Criteria) {
  const n = name.trim().slice(0, 80);
  if (!n) return { error: "Give the segment a name." };
  // Only the definition is stored. Re-opening it re-runs the rule against today's data.
  // save_segment() is a narrow database function: the public key cannot write to any table directly.
  const { data, error } = await db().rpc("save_segment", {
    p_name: n, p_description: description.trim().slice(0, 300), p_criteria: cleanCriteria(criteria),
  });
  if (error) return { error: error.message };
  revalidatePath("/segments");
  return { id: data as number };
}
