import { AdminNav } from "@/components/admin";
import { Card } from "@/components/fields";
import { requireMe } from "@/lib/me";
import { ImportForm } from "./import-form";

export default async function ImportPage() {
  const { supabase } = await requireMe();
  const { data: isAdmin } = await supabase.rpc("has_role", { r: "admin" });
  if (!isAdmin) {
    return (
      <Card title="Admins only">
        <p className="text-slate-700">This page is for club admins.</p>
      </Card>
    );
  }
  // The years that membership types start in, to choose which types the member classes mean.
  const { data: types } = await supabase.from("membership_types").select("starts_on");
  const years = [...new Set((types ?? []).map((t: { starts_on: string }) => Number(t.starts_on.slice(0, 4))))].sort();
  const thisYear = Number(new Date().toLocaleDateString("en-CA", { timeZone: "Europe/London" }).slice(0, 4));

  return (
    <div className="space-y-6">
      <AdminNav current="import" />
      <p className="text-slate-700">
        Upload the member list. You&apos;ll see who will be added, grouped into families, before anything is saved.
        Uploading the same list again is safe: people already here are skipped (apart from filling in a blank first joined date).
      </p>
      <Card title="Spreadsheet">
        <ImportForm years={years} currentYear={years.includes(thisYear) ? thisYear : (years[0] ?? null)} />
      </Card>
    </div>
  );
}
