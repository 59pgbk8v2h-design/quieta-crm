"use server";
import { revalidatePath } from "next/cache";
import { admin, db } from "@/lib/supabase";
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
  const { data, error } = await admin()
    .from("segment")
    .insert({ name: n, description: description.trim().slice(0, 300) || null, criteria: cleanCriteria(criteria) })
    .select("segment_id")
    .single();
  if (error) return { error: error.message };
  revalidatePath("/segments");
  return { id: data.segment_id as number };
}
