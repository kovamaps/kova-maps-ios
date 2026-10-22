// Deletes the calling user's account and, for Sign in with Apple accounts, revokes Waypoint's
// access with Apple first, as Apple asks of apps that offer account deletion:
// https://developer.apple.com/documentation/sign_in_with_apple/revoke_tokens
//
// Revoking needs an Apple client secret, signed with a Sign in with Apple private key (.p8). That
// key must never ship inside the app, which is why this is a server function rather than app code.
//
// Deploy:  supabase functions deploy delete-account
// Secrets (Dashboard → Edge Functions → Secrets, or `supabase secrets set`):
//   APPLE_TEAM_ID      Q9AGJR7SC5
//   APPLE_CLIENT_ID    com.danielguzman.waypoint
//   APPLE_KEY_ID       the Key ID shown next to the Sign in with Apple key
//   APPLE_PRIVATE_KEY  the whole .p8 file, BEGIN/END lines included
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided automatically.
//
// Body: { "appleAuthorizationCode"?: string }. A code is single-use and expires after five
// minutes, so the app asks Apple for a fresh one right before calling this.

import { createClient } from "jsr:@supabase/supabase-js@2";
import { importPKCS8, SignJWT } from "npm:jose@5";

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });

async function appleClientSecret(): Promise<string> {
  const teamID = Deno.env.get("APPLE_TEAM_ID")!;
  const clientID = Deno.env.get("APPLE_CLIENT_ID")!;
  const keyID = Deno.env.get("APPLE_KEY_ID")!;
  const key = await importPKCS8(Deno.env.get("APPLE_PRIVATE_KEY")!, "ES256");
  return await new SignJWT({})
    .setProtectedHeader({ alg: "ES256", kid: keyID })
    .setIssuer(teamID)
    .setSubject(clientID)
    .setAudience("https://appleid.apple.com")
    .setIssuedAt()
    .setExpirationTime("5m")
    .sign(key);
}

async function revokeApple(authorizationCode: string): Promise<void> {
  const clientID = Deno.env.get("APPLE_CLIENT_ID")!;
  const secret = await appleClientSecret();
  const form = (fields: Record<string, string>) =>
    ({ method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: new URLSearchParams(fields) });

  // The code only proves who the user is; revoking needs the refresh token it exchanges for.
  const tokenResponse = await fetch("https://appleid.apple.com/auth/token", form({
    client_id: clientID, client_secret: secret, code: authorizationCode, grant_type: "authorization_code",
  }));
  if (!tokenResponse.ok) throw new Error(`Apple token exchange failed: ${tokenResponse.status} ${await tokenResponse.text()}`);
  const { refresh_token: refreshToken } = await tokenResponse.json();
  if (!refreshToken) throw new Error("Apple returned no refresh token");

  const revokeResponse = await fetch("https://appleid.apple.com/auth/revoke", form({
    client_id: clientID, client_secret: secret, token: refreshToken, token_type_hint: "refresh_token",
  }));
  if (!revokeResponse.ok) throw new Error(`Apple revoke failed: ${revokeResponse.status}`);
}

Deno.serve(async (request) => {
  if (request.method !== "POST") return json(405, { error: "POST only" });

  // Who's asking comes from their own session token, never from the request body.
  const authorization = request.headers.get("Authorization") ?? "";
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: { user }, error: userError } = await admin.auth.getUser(authorization.replace(/^Bearer /, ""));
  if (userError || !user) return json(401, { error: "Not signed in" });

  const { appleAuthorizationCode } = await request.json().catch(() => ({}));
  if (appleAuthorizationCode) {
    try {
      await revokeApple(appleAuthorizationCode);
    } catch (error) {
      // Revoking is Apple's housekeeping; deleting the data is the user's actual request. Do the
      // deletion anyway and log the failure, rather than leaving their data in place over it.
      console.error(`Apple revoke failed for ${user.id}: ${error}`);
    }
  }

  // Cascades to sync_snapshots, traffic_reports and traffic_report_flags.
  const { error: deleteError } = await admin.auth.admin.deleteUser(user.id);
  if (deleteError) return json(500, { error: deleteError.message });
  return json(200, { deleted: true });
});
