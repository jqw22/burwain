import "server-only";
import { createClient } from "@supabase/supabase-js";
import { describeDevice } from "@/lib/device";
import { emailSendingEnabled, sendEmails } from "@/lib/mailer";
import { supabaseKey, supabaseUrl } from "./env";

// Adds a row to the login activity log (only superadmins can read it) as the person who just signed in.
// Uses the new session's token directly, as the session cookies may not be readable until the next request.
// Then emails the Login activity viewers (James, for now) to say who signed in, unless it was them.
// A failure here never stops someone signing in.
export async function recordSignIn(accessToken: string | undefined, method: "code" | "link", userAgent: string | null) {
  if (!accessToken) return;
  try {
    const client = createClient(supabaseUrl, supabaseKey, {
      global: { headers: { Authorization: `Bearer ${accessToken}` } },
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const device = describeDevice(userAgent);
    const { data, error } = await client.rpc("record_sign_in", { p_method: method, p_device: device });
    if (error) return console.error("Could not record sign-in", error.message);
    const notify = (data ?? []) as { notify_email: string; signed_in_name: string | null }[];
    if (notify.length && emailSendingEnabled()) await sendEmails(notify.map((n) => signInEmail(n.notify_email, n.signed_in_name ?? "Someone", method, device)));
  } catch (e) {
    console.error("Could not record sign-in", e);
  }
}

const escape = (s: string) => s.replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]!);

function signInEmail(to: string, who: string, method: "code" | "link", device: string | null) {
  const when = new Date().toLocaleString("en-GB", { weekday: "short", day: "numeric", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit", timeZone: "Europe/London" });
  const lines = [`${who} signed in to the Burwain app.`, "", `When: ${when}`, `How: email ${method}`, ...(device ? [`Device: ${device}`] : []), "", "See all sign-ins under Admin > Membership > Login activity."];
  return {
    to,
    subject: `Sign-in: ${who}`,
    text: lines.join("\n"),
    html: lines.map((l) => (l ? `<p style="margin:0 0 4px">${escape(l)}</p>` : "<br>")).join(""),
  };
}
