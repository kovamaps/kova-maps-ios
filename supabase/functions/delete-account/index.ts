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
//      (owner cron). The answer says whether the revocation is done or still queued. A job is
//      given up after 40 failed attempts or 30 days (queue.ts): its row and token are deleted
//      and the event logged.
//   5. The account's feedback went in step 3; its screenshots, queued there, are removed from
//      Storage here (SQL can't remove a Storage file). Any left over are removed by the retry run.
// The queue itself (claiming, backoff, the run's deadline) is queue.ts, tested with
// `node --test supabase/functions/delete-account/queue.test.ts`.
// `delete_my_account` (schema.sql) refuses Apple accounts, so they can only go this way.

import { createClient, type SupabaseClient } from 'jsr:@supabase/supabase-js@2'
import { createRemoteJWKSet, decodeJwt, importPKCS8, jwtVerify, SignJWT } from 'npm:jose@5'
import {
  type Abandoned, BATCH_DEADLINE_MS, type Job, type JobStore, type OrphanSweep, queueOrphanScreenshots,
  removeQueuedScreenshots, retryDue, sameSecret, SCREENSHOT_BATCH_BUDGET_MS, type ScreenshotStore, settle,
} from './queue.ts'

const APPLE_ISSUER = 'https://appleid.apple.com'
/** Every request to Apple is bounded, so a hung connection can't hold the function (or the
 *  retry job) until the platform kills it. */
const APPLE_TIMEOUT_MS = 10_000
const appleKeys = createRemoteJWKSet(new URL('https://appleid.apple.com/auth/keys'), { timeoutDuration: APPLE_TIMEOUT_MS })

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

async function revoke(refreshToken: string, clientID: string, deadline?: AbortSignal): Promise<void> {
  const request = form({
    client_id: clientID, client_secret: await appleClientSecret(clientID), token: refreshToken,
    token_type_hint: 'refresh_token',
  })
  const signal = deadline ? AbortSignal.any([deadline, request.signal]) : request.signal
  const response = await fetch(`${APPLE_ISSUER}/auth/revoke`, { ...request, signal })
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

const JOBS = 'pending_apple_revocations'

/** The queue's database calls (queue.ts), on the service-role client. */
function jobStore(admin: SupabaseClient, signal?: AbortSignal): JobStore {
  const withDeadline = <T extends { abortSignal(signal: AbortSignal): T }>(query: T): T =>
    signal ? query.abortSignal(signal) : query
  return {
    async due(now, limit) {
      const { data, error } = await withDeadline(admin.from(JOBS).select('id,client_id,refresh_token,attempts,next_attempt_at,created_at')
        .lte('next_attempt_at', now.toISOString()).order('next_attempt_at').limit(limit))
      return { data: data ?? [], error }
    },
    async claim(job, until) {
      const { data, error } = await withDeadline(admin.from(JOBS).update({ next_attempt_at: until.toISOString() })
        .eq('id', job.id).eq('next_attempt_at', job.next_attempt_at).select('id'))
      return { data: (data ?? []).length === 1, error }
    },
    async done(id) {
      const { error } = await withDeadline(admin.from(JOBS).delete().eq('id', id))
      return { error }
    },
    async failed(id, attempts, lastError, next) {
      const { error } = await withDeadline(admin.from(JOBS)
        .update({ attempts, last_error: lastError, next_attempt_at: next.toISOString() }).eq('id', id))
      return { error }
    },
    async expire(cutoff) {
      const { data, error } = await withDeadline(admin.from(JOBS).delete().lt('created_at', cutoff.toISOString())
        .select('id,attempts'))
      return { data: data ?? [], error }
    },
  }
}

/** Logged without the token: which job was given up, and why. */
function logAbandoned(job: Abandoned) {
  console.warn(`Apple revocation abandoned: job ${job.id} after ${job.attempts} attempt(s) (${
    job.reason === 'age' ? 'older than 30 days' : 'attempt limit'}); its refresh token was deleted`)
}

const SCREENSHOTS = 'pending_screenshot_deletions'
const SCREENSHOT_BUCKET = 'feedback-screenshots'

/** The screenshot queue's calls (queue.ts): the table on the service-role client, the files
 *  through the Storage API. */
function screenshotStore(admin: SupabaseClient, signal?: AbortSignal): ScreenshotStore {
  const withDeadline = <T extends { abortSignal(signal: AbortSignal): T }>(query: T): T =>
    signal ? query.abortSignal(signal) : query
  return {
    async queued(limit) {
      const { data, error } = await withDeadline(admin.from(SCREENSHOTS).select('name').order('queued_at').limit(limit))
      return { data: (data ?? []).map((row: { name: string }) => row.name), error }
    },
    async count() {
      const { count, error } = await withDeadline(admin.from(SCREENSHOTS).select('name', { count: 'exact', head: true }))
      return { data: count ?? 0, error }
    },
    async remove(names) {
      const { error } = await admin.storage.from(SCREENSHOT_BUCKET).remove(names)
      return { error }
    },
    async forget(names) {
      const { error } = await withDeadline(admin.from(SCREENSHOTS).delete().in('name', names))
      return { error }
    },
    async failed(names, lastError) {
      // Behind every other queued name, so the rest are tried first next time.
      const { error } = await withDeadline(admin.from(SCREENSHOTS)
        .update({ last_error: lastError, queued_at: new Date().toISOString() }).in('name', names))
      return { error }
    },
  }
}

/** The standalone orphan sweep (`public.queue_orphan_screenshots`), on the service-role client. */
function orphanSweep(admin: SupabaseClient, signal?: AbortSignal): OrphanSweep {
  return {
    async queueOrphans() {
      const call = admin.rpc('queue_orphan_screenshots', {})
      const { data, error } = await (signal ? call.abortSignal(signal) : call)
      return { data: typeof data === 'number' ? data : 0, error }
    },
  }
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
    // Compared in constant time: how long a refusal takes says nothing about the key.
    if (!(await sameSecret(token, env('SUPABASE_SERVICE_ROLE_KEY')))) return json(403, { error: 'Service role only' })
    // One attempt per due job (the queue's backoff is the retry), within the run's deadline.
    const runEnds = Date.now() + BATCH_DEADLINE_MS
    const deadline = AbortSignal.timeout(BATCH_DEADLINE_MS)
    const report = await retryDue(jobStore(admin, deadline), (token, clientID) => revoke(token, clientID, deadline))
    for (const problem of report.body.bookkeepingErrors) console.error(`Revocation queue: ${problem}`)
    report.abandoned.forEach(logAbandoned)
    // Screenshots whose feedback row never arrived (standalone installs; Tower's digest does
    // its own), then everything queued, those included.
    const orphans = await queueOrphanScreenshots(orphanSweep(admin, deadline))
    // Batch after batch until the queue is empty or the run's time is up (a sweep can queue 500).
    const screenshots = await removeQueuedScreenshots(screenshotStore(admin, deadline), { deadline: runEnds })
    const screenshotErrors = [...orphans.errors, ...screenshots.errors]
    for (const problem of screenshotErrors) console.error(`Screenshot queue: ${problem}`)
    // 500 on any error; 503 (like revocations not reached) while screenshots are still queued, so
    // the scheduler sees an unfinished run and the next one carries on.
    const status = report.status === 500 || screenshotErrors.length > 0 ? 500
      : screenshots.remaining !== 0 ? 503 : report.status
    return json(status, {
      ...report.body, orphanedScreenshotsQueued: orphans.queued, screenshotsRemoved: screenshots.removed,
      screenshotsRemaining: screenshots.remaining, screenshotErrors: screenshotErrors.length,
    })
  }

  // 1. Who is asking comes from their own session token, never from the body.
  const asCaller = createClient(env('SUPABASE_URL'), env('SUPABASE_ANON_KEY'), {
    global: { headers: { Authorization: authorization } },
    auth: { persistSession: false, autoRefreshToken: false },
  })
  const { data: { user }, error: userError } = await asCaller.auth.getUser(token)
  if (userError || !user) return json(401, { error: 'Not signed in' })

  // Auth verified this exact access token above. Forward only the session context needed
  // by Tower's live-session and approved-factor checks, never data from the request body.
  const claims = decodeJwt(token)
  if (claims.sub !== user.id || typeof claims.session_id !== 'string') {
    return json(403, { error: 'This sign-in has ended: sign in again to delete your account' })
  }
  const caller = {
    target: user.id,
    caller_session_id: claims.session_id,
    caller_aal: typeof claims.aal === 'string' ? claims.aal : 'aal1',
  }
  const { error: authorizationError } = await admin.rpc('authorize_account_deletion', caller)
  if (authorizationError) {
    if (authorizationError.code === '42501') return json(403, { error: authorizationError.message })
    console.error(`Deletion authorization failed: ${authorizationError.code ?? 'unknown'}`)
    return json(500, { error: 'Could not authorize deletion' })
  }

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
    ...caller,
    apple_client_id: appleRevocation?.clientID ?? null,
    apple_refresh_token: appleRevocation?.refreshToken ?? null,
  })
  if (deleteError) {
    if (deleteError.code === '42501') return json(403, { error: deleteError.message })
    console.error(`Deletion failed: ${deleteError.code ?? 'unknown'}`)
    return json(500, { error: 'Deletion failed' })
  }
  // A successful call means the transaction committed: the job (whose id it returns) is stored.

  // 5 (first, as it needs no Apple): the deleted feedback's screenshots. One batch, so the person
  //    isn't kept waiting on the whole queue. Best effort: whatever is left stays queued for the
  //    retry run, and the account is deleted either way.
  const screenshots = await removeQueuedScreenshots(screenshotStore(admin), { deadline: Date.now() + SCREENSHOT_BATCH_BUDGET_MS })
  for (const problem of screenshots.errors) console.error(`Screenshot queue: ${problem}`)
  if (screenshots.remaining !== 0) console.warn(`Screenshot queue: ${screenshots.remaining ?? 'unknown'} left for the retry run`)

  // 4. Apple's grant, from the job just recorded. The job was stored claimed (leased for ten
  //    minutes), so the retry run leaves it to this request.
  if (!appleRevocation) return json(200, { deleted: true })
  const job: Job = {
    id: jobID as string, client_id: appleRevocation.clientID, refresh_token: appleRevocation.refreshToken,
    attempts: 0, next_attempt_at: '', created_at: new Date().toISOString(),
  }
  const failure = await revokeWithRetries(job.refresh_token, job.client_id)
  if (failure !== undefined) console.error(`Apple revoke deferred: ${failure}`)
  const result = await settle(jobStore(admin), job, failure, new Date())
  if (result.bookkeepingError) console.error(`Revocation queue: ${result.bookkeepingError}`)
  // The account is deleted either way. A job whose record failed is still stored (from step 3)
  // and comes due when its lease ends.
  return json(200, {
    deleted: true,
    appleRevocation: result.revoked ? 'done' : 'queued',
    ...(result.bookkeepingError ? { queueRecord: 'failed' } : {}),
  })
})
