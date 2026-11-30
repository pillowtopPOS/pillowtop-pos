import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { createAdminClient } from "@/lib/supabase/admin";
import { validateAddress, createAddressDeps, lookupCallerCompany } from "@/lib/address/server";

export async function POST(request: NextRequest) {
  const supabase = createClient();

  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) {
    return NextResponse.json({ error: "Not authenticated" }, { status: 401 });
  }

  const body = await request.json().catch(() => null);
  if (!body || typeof body !== "object") {
    return NextResponse.json({ error: "JSON body required" }, { status: 400 });
  }

  const raw = body as Record<string, unknown>;
  const fields = {
    street: typeof raw.street === "string" ? raw.street : "",
    line2: typeof raw.line2 === "string" ? raw.line2 : "",
    city: typeof raw.city === "string" ? raw.city : "",
    state: typeof raw.state === "string" ? raw.state : "",
    zip: typeof raw.zip === "string" ? raw.zip : "",
  };
  if (!fields.street.trim()) {
    return NextResponse.json({ error: "street is required" }, { status: 400 });
  }
  if (Object.values(fields).some((v) => v.length > 200)) {
    return NextResponse.json({ error: "Input too long" }, { status: 400 });
  }

  const admin = createAdminClient();
  const companyId = await lookupCallerCompany(admin, user.id).catch(() => null);
  const deps = createAddressDeps({ userClient: supabase, adminClient: admin, companyId });

  const result = await validateAddress(user.id, fields, deps);
  return NextResponse.json(result.body, { status: result.status });
}
