import { NextResponse } from "next/server";
import { supabaseAdmin, supabaseServer } from "@/lib/supabase/server";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

// A sign-in code for another device, shown on one that is already signed in.
//
// Why it exists: an app added to the home screen keeps its own cookies, so a
// magic link opened from the mail app signs in the browser instead. And without
// custom SMTP, Supabase will not put a code into its emails (the template cannot
// be edited), so the code has to come from somewhere else. generateLink() mints
// the same one-time code an email would carry, without sending anything; the
// other device redeems it with verifyOtp({ email, token, type: "email" }).
//
// Only the signed-in owner gets a code, and only for their own address. A new
// code replaces the previous one.
export async function POST() {
  const supabase = await supabaseServer();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user?.email) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

  const { data, error } = await supabaseAdmin().auth.admin.generateLink({
    type: "magiclink",
    email: user.email,
  });
  const code = data?.properties?.email_otp;
  if (error || !code) {
    return NextResponse.json(
      { error: error?.message ?? "no_code" },
      { status: 502, headers: { "Cache-Control": "no-store" } },
    );
  }
  return NextResponse.json(
    { email: user.email, code },
    { headers: { "Cache-Control": "no-store" } },
  );
}
