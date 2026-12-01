import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import TaxSettings from "@/components/TaxSettings";

// Tax settings are gated by the tax.manage permission inside the
// component (has_permission), not by role: a non-owner/admin who is
// granted tax.manage still gets in, and everyone else sees the plain
// no-access message rather than a redirect.
export default async function TaxSettingsPage() {
  const supabase = createClient();

  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) {
    redirect("/login");
  }

  return <TaxSettings />;
}
