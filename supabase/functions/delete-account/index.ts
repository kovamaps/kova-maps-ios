// Deletes the calling user's account and, for Sign in with Apple accounts, revokes Kova's access
// with Apple, as Apple asks of apps that offer account deletion:
// https://developer.apple.com/documentation/sign_in_with_apple/revoke_tokens
//
// Revoking needs an Apple client secret signed with a Sign in with Apple private key (.p8). That
// key must never ship inside the app, which is why this is a server function, not app code.
// NOT deployed by the app's build. Owner steps: docs/account-deletion.md.
//   supabase secrets set APPLE_TEAM_ID=Q9AGJR7SC5 \
//     APPLE_CLIENT_ID=com.danielguzman.waypoint.mapbox,com.danielguzman.waypoint \
//     APPLE_KEY_ID=<Key ID of the Sign in with Apple key> APPLE_PRIVATE_KEY="$(cat AuthKey_XXXX.p8)"
//   supabase functions deploy delete-account
// SUPABASE_URL, SUPABASE_ANON_KEY and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase.
//
// Body: { "appleAuthorizationCode"?: string, "appleClientId"?: string }. For an Apple account
// both are required: a fresh, single-use code (the app asks Apple to confirm right before
// calling this) and the bundle id it was issued to, which must be listed in APPLE_CLIENT_ID.
//
// Order, for an Apple account:
//   1. The caller comes from their own session token, never from the body.
//   2. The code is exchanged with Apple, and the id_token Apple returns is verified (signature
//      against Apple's keys, issuer, audience = the bundle id) and its `sub` must be the
//      caller's linked Apple identity: nobody can revoke (or delete) with someone else's code.
//      Any failure here: nothing is deleted or revoked.
//   3. The account is deleted (cascades in schema.sql). Failure: nothing is revoked.
//   4. The refresh token is revoked, retried; if Apple stays unreachable it's queued in
//      public.pending_apple_revocations (service role only) and retried by `{"retryPending": true}` called with
//      the service role key (owner cron), so a revocation is never silently lost.
// `delete_my_account` (schema.sql) refuses Apple accounts, so they can only go this way.

import { createClient } from 'jsr:@supabase/supabase-js@2'
import { createRemoteJWKSet, importPKCS8, jwtVerify, SignJWT } from 'npm:jose@5'

const APPLE_ISSUER = 'https://appleid.apple.com'
const appleKeys = createRemoteJWKSet(new URL('https://appleid.apple.com/auth/keys'))

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } })

const env = (name: string) => {
  const value = Deno.env.get(name)
  if (!value) throw new Error(`${name} not configured`)
  return value
}

/** The bundle ids allowed to sign in to this project (APPLE_CLIENT_ID, comma separated). */
function allowedClientIDs(): string[] {
  return (Deno.env.get('APPLE_CLIENT_ID') ?? '').split(',').map((id) => id.trim()).filter(Boolean)
}

async function appleClientSecret(clientID: string): Promise<string> {
  const key = await importPKCS8(env('APPLE_PRIVATE_KEY'), 'ES256')
  return await new SignJWT({})
    .setProtectedHeader({ alg: 'ES256', kid: env('APPLE_KEY_ID') })
    .setIssuer(env('APPLE_TEAM_ID'))
    .setSubject(clientID)
    .setAudience(APPLE_ISSUER)
    .setIssuedAt()
    .setExpirationTime('5m')
    .sign(key)
}

const form = (fields: Record<string, string>) => ({
  method: 'POST',
  headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
  body: new URLSearchParams(fields),
})

/** Exchanges the code and returns the refresh token, only if Apple's id_token is `appleSub`'s. */
async function exchangeForCaller(code: string, clientID: string, appleSub: string): Promise<string> {
  const response = await fetch(`${APPLE_ISSUER}/auth/token`, form({
    client_id: clientID, client_secret: await appleClientSecret(clientID), code, grant_type: 'authorization_code',
  }))
  if (!response.ok) throw new Error(`Apple token exchange failed: ${response.status}`)
  const { refresh_token: refreshToken, id_token: idToken } = await response.json()
  if (typeof refreshToken !== 'string' || typeof idToken !== 'string') throw new Error('Apple returned no tokens')
  const { payload } = await jwtVerify(idToken, appleKeys, { issuer: APPLE_ISSUER, audience: clientID })
  if (payload.sub !== appleSub) throw new Error('The Apple confirmation is for a different Apple ID')
  return refreshToken
}

async function revoke(refreshToken: string, clientID: string): Promise<void> {
  const response = await fetch(`${APPLE_ISSUER}/auth/revoke`, form({
    client_id: clientID, client_secret: await appleClientSecret(clientID), token: refreshToken,
    token_type_hint: 'refresh_token',
  }))
  if (!response.ok) throw new Error(`Apple revoke failed: ${response.status}`)
}

async function revokeWithRetries(refreshToken: string, clientID: string): Promise<string | undefined> {
  let last = 'unknown error'
  for (let attempt = 0; attempt < 3; attempt++) {
    try {
      await revoke(refreshToken, clientID)
      return undefined
    } catch (error) {
      last = error instanceof Error ? error.message : last
      await new Promise((resolve) => setTimeout(resolve, 500 * 2 ** attempt))
    }
  }
  return last
}

// deno-lint-ignore no-explicit-any
async function retryPending(admin: any): Promise<Response> {
  const { data: rows, error } = await admin.from('pending_apple_revocations')
    .select('id,client_id,refresh_token,attempts').order('created_at').limit(50)
  if (error) return json(500, { error: 'Could not read pending revocations' })
  let revoked = 0
  for (const row of rows ?? []) {
    const failure = await revokeWithRetries(row.refresh_token, row.client_id)
    if (failure === undefined) {
      await admin.from('pending_apple_revocations').delete().eq('id', row.id)
      revoked++
    } else {
      await admin.from('pending_apple_revocations')
        .update({ attempts: row.attempts + 1, last_error: failure }).eq('id', row.id)
    }
  }
  return json(200, { revoked, remaining: (rows?.length ?? 0) - revoked })
}

Deno.serve(async (request) => {
  if (request.method !== 'POST') return json(405, { error: 'POST only' })
  const authorization = request.headers.get('Authorization') ?? ''
  if (!authorization.startsWith('Bearer ')) return json(401, { error: 'Not signed in' })
  const token = authorization.slice(7)
  const admin = createClient(env('SUPABASE_URL'), env('SUPABASE_SERVICE_ROLE_KEY'), {
    auth: { persistSession: false, autoRefreshToken: false },
  })
  const body = await request.json().catch(() => ({}))

  // The owner's retry job for revocations Apple couldn't take at the time.
  if (body?.retryPending === true) {
    if (token !== env('SUPABASE_SERVICE_ROLE_KEY')) return json(403, { error: 'Service role only' })
    return await retryPending(admin)
  }

  // 1. Who is asking comes from their own session token, never from the body.
  const asCaller = createClient(env('SUPABASE_URL'), env('SUPABASE_ANON_KEY'), {
    global: { headers: { Authorization: authorization } },
    auth: { persistSession: false, autoRefreshToken: false },
  })
  const { data: { user }, error: userError } = await asCaller.auth.getUser(token)
  if (userError || !user) return json(401, { error: 'Not signed in' })

  // 2. An Apple account proves it's this Apple ID before anything happens.
  const apple = user.identities?.find((identity) => identity.provider === 'apple')
  let appleRevocation: { refreshToken: string; clientID: string } | undefined
  if (apple) {
    const appleSub = (apple.identity_data?.sub as string | undefined) ?? apple.id
    const code = typeof body?.appleAuthorizationCode === 'string' ? body.appleAuthorizationCode : ''
    const clientID = typeof body?.appleClientId === 'string' ? body.appleClientId : ''
    if (!code || code.length > 1024) return json(400, { error: 'Confirm with Apple to delete this account' })
    if (!allowedClientIDs().includes(clientID)) return json(400, { error: 'Unknown app' })
    try {
      appleRevocation = { refreshToken: await exchangeForCaller(code, clientID, appleSub), clientID }
    } catch (error) {
      // Logged without the code or any token.
      console.error(`Apple confirmation refused: ${error instanceof Error ? error.message : 'unknown error'}`)
      return json(403, { error: 'Apple could not confirm this account. Try again.' })
    }
  }

  // 3. The deletion: the caller's own row in auth.users, and everything that references it.
  const { error: deleteError } = await admin.auth.admin.deleteUser(user.id)
  if (deleteError) return json(500, { error: 'Deletion failed' })

  // 4. Then Apple's grant, queued for the retry job if Apple can't be reached.
  if (appleRevocation) {
    const failure = await revokeWithRetries(appleRevocation.refreshToken, appleRevocation.clientID)
    if (failure !== undefined) {
      console.error(`Apple revoke deferred: ${failure}`)
      await admin.from('pending_apple_revocations')
        .insert({ client_id: appleRevocation.clientID, refresh_token: appleRevocation.refreshToken, last_error: failure })
    }
  }
  return json(200, { deleted: true })
})
