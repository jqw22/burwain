import "server-only";
import { cache } from "react";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";

// Each page asks the database a few questions about who is signed in. The answers are remembered for the
// rest of that page load (cache), so the top bar and the page share them instead of asking twice, and
// the questions are asked together rather than one after another. Every round trip to the database counts.
const myClient = cache(() => createClient());

// First sign-in attaches this login to the member record with the same email; after that it just
// returns the member's id (or null for an unmatched login).
export const myPersonId = cache(async () => {
  const supabase = await myClient();
  const { data } = await supabase.rpc("link_my_account");
  return (data as string | null) ?? null;
});

// Which roles the signed-in login holds (superadmins pass every check).
export const myRoles = cache(async () => {
  const supabase = await myClient();
  const [{ data: a }, { data: f }, { data: s }] = await Promise.all([
    supabase.rpc("has_role", { r: "admin" }),
    supabase.rpc("has_role", { r: "finance" }),
    supabase.rpc("has_role", { r: "superadmin" }),
  ]);
  return { admin: Boolean(a), finance: Boolean(f), superadmin: Boolean(s) };
});

export type Person = {
  id: string;
  household_id: string | null;
  title: string | null;
  first_name: string;
  last_name: string;
  date_of_birth: string | null;
  email: string | null;
  mobile: string | null;
  whatsapp: boolean;
  emergency_contact_name: string | null;
  emergency_contact_mobile: string | null;
  first_joined_on: string | null;
  directory_opt_out: boolean;
  emails_unsubscribed_at: string | null;
};

export const PERSON_FIELDS =
  "id, household_id, title, first_name, last_name, date_of_birth, email, mobile, whatsapp, emergency_contact_name, emergency_contact_mobile, first_joined_on, directory_opt_out, emails_unsubscribed_at";

// The signed-in member's id, or a redirect home (which explains an unmatched login).
export async function requireMe() {
  const [supabase, personId] = await Promise.all([myClient(), myPersonId()]);
  if (!personId) redirect("/");
  return { supabase, personId };
}

// Empty form fields become null.
export function text(form: FormData, name: string): string | null {
  const v = String(form.get(name) ?? "").trim();
  return v === "" ? null : v;
}

// WhatsApp ticked but no mobile number given (prefix is for the p0_, p1_... fields on Join and Add new member).
export function whatsappWithoutMobile(form: FormData, prefix = ""): boolean {
  return form.get(`${prefix}whatsapp`) === "on" && !text(form, `${prefix}mobile`);
}

// "Club news by email" is stored as the date they unsubscribed (blank = they get club news).
// Unticking keeps the original date if they had already unsubscribed.
export function unsubscribedAt(form: FormData): string | null {
  if (form.get("club_news") === "on") return null;
  return text(form, "unsubscribed_before") ?? new Date().toISOString();
}

export const WHATSAPP_NEEDS_MOBILE = "To tick WhatsApp, please add a mobile number too.";

// The signed-in member plus whether they hold a role (superadmins pass every check).
export async function meWithRole(role: "admin" | "finance" | "superadmin") {
  const [me, roles] = await Promise.all([requireMe(), myRoles()]);
  return { ...me, allowed: roles[role] };
}

// What the signed-in person may do in the admin areas. Admins manage Membership and Communications;
// finance logins can look at those areas but not change them. Finance manages the Finance area and
// admins can only look at it. Superadmins pass every check and also manage roles and club titles.
export async function adminAccess() {
  const [me, roles] = await Promise.all([requireMe(), myRoles()]);
  const isAdmin = roles.admin;
  const isFinance = roles.finance;
  return { ...me, isAdmin, isFinance, isSuper: roles.superadmin, canView: isAdmin || isFinance };
}

export function ageOn(dob: string | null, on = new Date()) {
  if (!dob) return null;
  const d = new Date(dob);
  let age = on.getFullYear() - d.getFullYear();
  if (on < new Date(on.getFullYear(), d.getMonth(), d.getDate())) age -= 1;
  return age;
}

export function ukDate(iso: string | null) {
  if (!iso) return "";
  return new Date(iso).toLocaleDateString("en-GB", { day: "numeric", month: "short", year: "numeric" });
}

export function pounds(pence: number) {
  return `£${(pence / 100).toFixed(pence % 100 === 0 ? 0 : 2)}`;
}
