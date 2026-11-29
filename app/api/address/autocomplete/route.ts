import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { autocompleteAddress } from "@/lib/address/server";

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

  const { input, sessionToken } = body as { input?: unknown; sessionToken?: unknown };
  if (typeof input !== "string" || !input.trim()) {
    return NextResponse.json({ error: "input is required" }, { status: 400 });
  }
  if (input.length > 200 || (typeof sessionToken === "string" && sessionToken.length > 200)) {
    return NextResponse.json({ error: "Input too long" }, { status: 400 });
  }

  const result = await autocompleteAddress(
    user.id,
    input,
    typeof sessionToken === "string" && sessionToken ? sessionToken : null
  );
  return NextResponse.json(result.body, { status: result.status });
}
