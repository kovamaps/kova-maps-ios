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
//   3. One database transaction (`delete_account_queuing_revocation`, schema.sql, service role
//      only) records the revocation job (the refresh token, in public.pending_apple_revocations)
//      AND deletes the account. Both or neither: an account is never gone without a durable
//      record of the grant still to revoke. Failure: 500, nothing deleted, never "deleted".
//   4. The refresh token is revoked (retried) and its job removed. If Apple stays unreachable the
//      job stays, with the error, for `{"retryPending": true}` called with the service role key
//      (owner cron). The answer says whether the revocation is done or still queued.
// `delete_my_account` (schema.sql) refuses Apple accounts, so they can only go this way.

import { createClient } from 'jsr:@supabase/supabase-js@2'
import { createRemoteJWKSet, importPKCS8, jwtVerify, SignJWT } from 'npm:jose@5'

const APPLE_ISSUER = 'https://appleid.apple.com'
/** Every request to Apple is bounded, so a hung connection can't hold the function (or the
 *  retry job) until the platform kills it. */
const APPLE_TIMEOUT_MS = 10_000
const appleKeys = createRemoteJWKSet(new URL('https://appleid.apple.com/auth/keys'), { timeoutDuration: APPLE_TIMEOUT_MS })

/** Retry backoff for a revocation Apple didn't take: 5 minutes, doubling, at most a day. */
const RETRY_BASE_MS = 5 * 60_000
const RETRY_MAX_MS = 24 * 60 * 60_000
const nextAttempt = (attempts: number) =>
  new Date(Date.now() + Math.min(RETRY_BASE_MS * 2 ** Math.max(attempts - 1, 0), RETRY_MAX_MS)).toISOString()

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
  signal: AbortSignal.timeout(APPLE_TIMEOUT_MS),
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
/** Revokes one queued job and settles its row: removed when done, its error recorded if not.
 *  True only when the grant is revoked AND the row is gone (a row left behind is just revoked
 *  again by the retry job, which Apple accepts). */
// deno-lint-ignore no-explicit-any
async function runJob(admin: any, job: { id: string; client_id: string; refresh_token: string; attempts: number }): Promise<boolean> {
  const failure = await revokeWithRetries(job.refresh_token, job.client_id)
  if (failure === undefined) {
    const { error } = await admin.from('pending_apple_revocations').delete().eq('id', job.id)
    if (error) console.error('Apple revoke done, job row left for the retry job')
    return !error
  }
  console.error(`Apple revoke deferred: ${failure}`)
  const attempts = job.attempts + 1
  await admin.from('pending_apple_revocations')
    .update({ attempts, last_error: failure, next_attempt_at: nextAttempt(attempts) }).eq('id', job.id)
  return false
}

// deno-lint-ignore no-explicit-any
async function retryPending(admin: any): Promise<Response> {
  // Only the jobs that are due, oldest due first: one Apple won't take waits its backoff
  // instead of being retried on every run.
  const { data: rows, error } = await admin.from('pending_apple_revocations')
    .select('id,client_id,refresh_token,attempts').lte('next_attempt_at', new Date().toISOString())
    .order('next_attempt_at').limit(50)
  if (error) return json(500, { error: 'Could not read pending revocations' })
  let revoked = 0
  for (const row of rows ?? []) {
    if (await runJob(admin, row)) revoked++
  }
  return json(200, { revoked, deferred: (rows?.length ?? 0) - revoked })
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

  // 3. The revocation job and the deletion (the caller's own row in auth.users, and everything
  //    that references it), in one transaction.
  const { data: jobID, error: deleteError } = await admin.rpc('delete_account_queuing_revocation', {
    target: user.id,
    apple_client_id: appleRevocation?.clientID ?? null,
    apple_refresh_token: appleRevocation?.refreshToken ?? null,
  })
  if (deleteError) {
    console.error(`Deletion failed: ${deleteError.code ?? 'unknown'}`)
    return json(500, { error: 'Deletion failed' })
  }
  // A successful call means the transaction committed: the job (whose id it returns) is stored.

  // 4. Apple's grant, from the job just recorded.
  if (!appleRevocation) return json(200, { deleted: true })
  const done = await runJob(admin, {
    id: jobID as string, client_id: appleRevocation.clientID, refresh_token: appleRevocation.refreshToken, attempts: 0,
  })
  return json(200, { deleted: true, appleRevocation: done ? 'done' : 'queued' })
})
