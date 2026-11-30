import type { Metadata } from "next";
import Link from "next/link";
import { TopNav } from "@/components/top-nav";
import { myRoles } from "@/lib/me";
import { createClient } from "@/lib/supabase/server";
import "./globals.css";

export const metadata: Metadata = {
  title: "Burwain Members",
  description: "Membership, renewals and club communications",
};

export default async function RootLayout({ children }: LayoutProps<"/">) {
  // Visitors who aren't logged in (on the Join or login pages) only see a Log in link.
  const supabase = await createClient();
  // The club logo from the email Templates page, shown at the left of the top bar if one has been uploaded.
  // Asked for at the same time as the login check, to save a round trip to the database.
  const logoQuery = supabase.rpc("club_logo_id").then((r) => r);
  const { data } = await supabase.auth.getClaims();
  const signedIn = Boolean(data?.claims);
  // The Admin link is only for admin and finance logins (superadmins pass every role check).
  // The page itself usually needs the same answer, so it is shared with it (see myRoles).
  const [roles, { data: logoId }] = await Promise.all([signedIn ? myRoles() : null, logoQuery]);
  const showAdmin = Boolean(roles && (roles.admin || roles.finance));
  const logo = typeof logoId === "string" ? (
    // eslint-disable-next-line @next/next/no-img-element
    <img src={`/email-images/${logoId}`} alt="Burwain" className="-my-2 h-10 w-auto" />
  ) : null;
  return (
    <html lang="en-GB" className="h-full antialiased">
      <body className="min-h-full flex flex-col">
        <header className="border-b border-slate-200 bg-white print:hidden">
          <nav className="mx-auto flex max-w-5xl flex-wrap items-center gap-x-6 gap-y-2 px-4 py-4">
            {signedIn ? (
              <>
                {logo}
                <TopNav showAdmin={showAdmin} />
              </>
            ) : (
              <>
                {logo ?? <span className="font-semibold text-sky-900">Burwain</span>}
                <Link href="/login" className="text-sm text-slate-700 hover:text-sky-900">
                  Log in
                </Link>
              </>
            )}
          </nav>
        </header>
        <main className="mx-auto w-full max-w-5xl flex-1 px-4 py-8 print:max-w-none print:p-0">{children}</main>
        <footer className="border-t border-slate-200 bg-white print:hidden">
          <div className="mx-auto max-w-5xl px-4 py-4 text-sm text-slate-500">
            <Link href="/privacy" className="hover:text-sky-900 hover:underline">
              Privacy notice
            </Link>
          </div>
        </footer>
      </body>
    </html>
  );
}
