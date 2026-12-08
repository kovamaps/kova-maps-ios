// The Apple revocation queue (public.pending_apple_revocations): how a job is tried, settled and
// retried. No imports and no I/O of its own, so the same file runs in the edge function (Deno)
// and under `node --test supabase/functions/delete-account/queue.test.ts`, with the database
// and Apple passed in.

export interface Job {
  id: string
  client_id: string
  refresh_token: string
  attempts: number
  /** As the database returned it: the claim is conditional on this exact value. */
  next_attempt_at: string
}

/** A database call's outcome; `error` is set when it failed. */
export interface Outcome<T = undefined> {
  data?: T
  error?: unknown
}

export interface JobStore {
  /** Jobs whose `next_attempt_at` has passed, the longest due first. */
  due(now: Date, limit: number): Promise<Outcome<Job[]>>
  /** Moves `next_attempt_at` to `until` only if it still is `job.next_attempt_at`; `data` is
   *  whether this caller now holds the job (another run may have claimed it first). */
  claim(job: Job, until: Date): Promise<Outcome<boolean>>
  /** The grant is revoked: the job goes. */
  done(id: string): Promise<Outcome>
  /** Apple didn't take it: the attempt, its error and the next time to try. */
  failed(id: string, attempts: number, lastError: string, next: Date): Promise<Outcome>
}

/** Revokes one refresh token with Apple; throws on any failure (it bounds its own requests). */
export type Revoke = (refreshToken: string, clientID: string) => Promise<void>

/** How long a claimed job is held: a run killed mid-attempt leaves it due again only after this. */
export const LEASE_MS = 10 * 60_000
/** The retry run stops claiming jobs past this, well inside the platform's time limit. */
export const BATCH_DEADLINE_MS = 50_000
/** The longest one attempt can take (Apple's 10 s request timeout plus signing and the
 *  database): no job is claimed with less than this left before the deadline. */
export const ATTEMPT_BUDGET_MS = 15_000
export const BATCH_LIMIT = 50

/** The wait after the `attempts`th failure: 5 minutes, doubling, at most a day. */
export function backoffMs(attempts: number): number {
  return Math.min(5 * 60_000 * 2 ** Math.max(attempts - 1, 0), 24 * 60 * 60_000)
}

function message(error: unknown): string {
  if (typeof error === 'object' && error !== null && 'message' in error && typeof error.message === 'string') {
    return error.message
  }
  return typeof error === 'string' ? error : 'unknown error'
}

/** Records an attempt's result on its job. `bookkeepingError` is set when the database refused
 *  that record (the job then stays as claimed and comes due again when its lease ends). */
export async function settle(
  store: JobStore, job: Job, failure: string | undefined, now: Date,
): Promise<{ revoked: boolean; bookkeepingError?: string }> {
  if (failure === undefined) {
    const { error } = await store.done(job.id)
    // Revoked either way; a row left behind is revoked again later, which Apple accepts.
    return error ? { revoked: true, bookkeepingError: `could not remove job: ${message(error)}` } : { revoked: true }
  }
  const attempts = job.attempts + 1
  const { error } = await store.failed(job.id, attempts, failure, new Date(now.getTime() + backoffMs(attempts)))
  return error ? { revoked: false, bookkeepingError: `could not record failure: ${message(error)}` } : { revoked: false }
}

export interface RunReport {
  status: number
  body: {
    revoked: number
    deferred: number
    /** Claimed by another run first. */
    skipped: number
    /** Due rows observed but left outside the time or batch limit (a lower bound). */
    notReached: number
    bookkeepingErrors: string[]
  }
}

/** One retry run: the due jobs, one attempt each, inside the deadline. Status 500 when the
 *  database refused any read or record, so the owner's scheduler sees it. */
export async function retryDue(
  store: JobStore, revoke: Revoke,
  { now = () => Date.now(), deadlineMs = BATCH_DEADLINE_MS, attemptBudgetMs = ATTEMPT_BUDGET_MS, limit = BATCH_LIMIT } = {},
): Promise<RunReport> {
  const started = now()
  const body: RunReport['body'] = { revoked: 0, deferred: 0, skipped: 0, notReached: 0, bookkeepingErrors: [] }
  const { data: jobs, error } = await store.due(new Date(started), limit + 1)
  if (error) {
    body.bookkeepingErrors.push(`could not read due jobs: ${message(error)}`)
    return { status: 500, body }
  }
  const due = jobs ?? []
  const list = due.slice(0, limit)
  body.notReached = due.length - list.length
  for (let index = 0; index < list.length; index++) {
    const job = list[index]
    if (now() - started > deadlineMs - attemptBudgetMs) {
      body.notReached += list.length - index
      break
    }
    // Claimed before the attempt, so a run killed during it doesn't leave the job due at once.
    const claim = await store.claim(job, new Date(now() + LEASE_MS))
    if (claim.error) {
      body.bookkeepingErrors.push(`could not claim job ${job.id}: ${message(claim.error)}`)
      continue
    }
    if (!claim.data) {
      body.skipped++
      continue
    }
    if (now() - started >= deadlineMs) {
      body.notReached += list.length - index
      break
    }
    let failure: string | undefined
    try {
      await revoke(job.refresh_token, job.client_id)
    } catch (error) {
      failure = message(error)
    }
    const result = await settle(store, job, failure, new Date(now()))
    if (result.revoked) body.revoked++
    else body.deferred++
    if (result.bookkeepingError) body.bookkeepingErrors.push(`job ${job.id}: ${result.bookkeepingError}`)
  }
  if (body.bookkeepingErrors.length > 0) return { status: 500, body }
  return { status: body.notReached > 0 ? 503 : 200, body }
}
