// Deletes the calling user's account and, for Sign in with Apple accounts, first revokes Kova's
// access with Apple, as Apple asks of apps that offer account deletion:
// https://developer.apple.com/documentation/sign_in_with_apple/revoke_tokens
//
// Revoking needs an Apple client secret signed with a Sign in with Apple private key (.p8). That
// key must never ship inside the app, which is why this is a server function, not app code.
// NOT deployed by the app's build. Owner steps (docs/account-deletion.md):
//   supabase functions deploy delete-account
//   supabase secrets set APPLE_TEAM_ID=Q9AGJR7SC5 \
//     APPLE_CLIENT_ID=com.danielguzman.waypoint.mapbox,com.danielguzman.waypoint \
//     APPLE_KEY_ID=<Key ID of the Sign in with Apple key> APPLE_PRIVATE_KEY="$(cat AuthKey_XXXX.p8)"
// APPLE_CLIENT_ID lists every bundle id that signs in to this project (the Mapbox and MapKit apps
// share it); a code is exchanged under the one the app names, if it's listed, else the first.
// SUPABASE_URL and SUPABASE_ANON_KEY are provided by Supabase. No service-role key is used: the
// deletion is the caller's own `delete_my_account` (supabase/schema.sql), run with their token.
//
// Body: { "appleAuthorizationCode"?: string, "appleClientId"?: string }. A code is single-use and expires after five
// minutes, so the app asks Apple for a fresh one right before calling this. Until this function
// is deployed the app gets a 404 and calls `delete_my_account` itself (no Apple revoke).

import { createClient } from 'jsr:@supabase/supabase-js@2'
import { importPKCS8, SignJWT } from 'npm:jose@5'

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } })

async function appleClientSecret(clientID: string): Promise<string> {
  const key = await importPKCS8(Deno.env.get('APPLE_PRIVATE_KEY')!, 'ES256')
  return await new SignJWT({})
    .setProtectedHeader({ alg: 'ES256', kid: Deno.env.get('APPLE_KEY_ID')! })
    .setIssuer(Deno.env.get('APPLE_TEAM_ID')!)
    .setSubject(clientID)
    .setAudience('https://appleid.apple.com')
    .setIssuedAt()
    .setExpirationTime('5m')
    .sign(key)
}

/** The configured bundle ids; `requested` if it's one of them, else the first. */
function appleClientID(requested: unknown): string {
  const allowed = (Deno.env.get('APPLE_CLIENT_ID') ?? '').split(',').map((id) => id.trim()).filter(Boolean)
  if (allowed.length === 0) throw new Error('APPLE_CLIENT_ID not configured')
  return typeof requested === 'string' && allowed.includes(requested) ? requested : allowed[0]
}

async function revokeApple(authorizationCode: string, clientID: string): Promise<void> {
  const secret = await appleClientSecret(clientID)
  const form = (fields: Record<string, string>) => ({
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams(fields),
  })
  // The code only proves who the user is; revoking needs the refresh token it exchanges for.
  const token = await fetch('https://appleid.apple.com/auth/token', form({
    client_id: clientID, client_secret: secret, code: authorizationCode, grant_type: 'authorization_code',
  }))
  if (!token.ok) throw new Error(`Apple token exchange failed: ${token.status}`)
  const { refresh_token: refreshToken } = await token.json()
  if (!refreshToken) throw new Error('Apple returned no refresh token')
  const revoke = await fetch('https://appleid.apple.com/auth/revoke', form({
    client_id: clientID, client_secret: secret, token: refreshToken, token_type_hint: 'refresh_token',
  }))
  if (!revoke.ok) throw new Error(`Apple revoke failed: ${revoke.status}`)
}

Deno.serve(async (request) => {
  if (request.method !== 'POST') return json(405, { error: 'POST only' })

  // Who is asking comes from their own session token, never from the body.
  const authorization = request.headers.get('Authorization') ?? ''
  if (!authorization.startsWith('Bearer ')) return json(401, { error: 'Not signed in' })
  const asCaller = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, {
    global: { headers: { Authorization: authorization } },
    auth: { persistSession: false, autoRefreshToken: false },
  })
  const { data: { user }, error: userError } = await asCaller.auth.getUser(authorization.slice(7))
  if (userError || !user) return json(401, { error: 'Not signed in' })

  const body = await request.json().catch(() => ({}))
  const code = typeof body?.appleAuthorizationCode === 'string' ? body.appleAuthorizationCode : undefined
  if (code && code.length <= 1024) {
    try {
      await revokeApple(code, appleClientID(body?.appleClientId))
    } catch (error) {
      // Revoking is Apple's housekeeping; deleting the data is what the person asked for. Delete
      // anyway and log (without the code or any token).
      console.error(`Apple revoke failed: ${error instanceof Error ? error.message : 'unknown error'}`)
    }
  }

  // The same deletion the app falls back to: the caller's own row in auth.users, and everything
  // that references it (cascades in schema.sql).
  const { error: deleteError } = await asCaller.rpc('delete_my_account')
  if (deleteError) return json(500, { error: 'Deletion failed' })
  return json(200, { deleted: true })
})
