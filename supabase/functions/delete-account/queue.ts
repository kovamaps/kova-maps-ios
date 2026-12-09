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
  /** When the job was queued (the account's deletion): the age limit counts from here. */
  created_at: string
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
  /** Deletes every job queued before `cutoff`, attempted or not; `data` is what went. */
  expire(cutoff: Date): Promise<Outcome<Array<{ id: string; attempts: number }>>>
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
/** A job is given up after this many failed attempts (about 30 days at the one-a-day cap)... */
export const MAX_ATTEMPTS = 40
/** ...or once it is this old, whichever comes first. Its row, refresh token included, is deleted
 *  and the event logged: the token isn't kept for ever on the chance Apple takes it one day. */
export const MAX_AGE_MS = 30 * 24 * 60 * 60_000

/** A job given up on: why, after how many attempts. No token. */
export interface Abandoned {
  id: string
  attempts: number
  reason: 'attempts' | 'age'
}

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
 *  that record (the job then stays as claimed and comes due again when its lease ends). A failure
 *  that reaches MAX_ATTEMPTS, or a job older than MAX_AGE_MS, deletes the job (`abandoned`). */
export async function settle(
  store: JobStore, job: Job, failure: string | undefined, now: Date,
): Promise<{ revoked: boolean; bookkeepingError?: string; abandoned?: Abandoned }> {
  if (failure === undefined) {
    const { error } = await store.done(job.id)
    // Revoked either way; a row left behind is revoked again later, which Apple accepts.
    return error ? { revoked: true, bookkeepingError: `could not remove job: ${message(error)}` } : { revoked: true }
  }
  const attempts = job.attempts + 1
  const queued = Date.parse(job.created_at)
  const reason = attempts >= MAX_ATTEMPTS ? 'attempts' as const
    : Number.isFinite(queued) && now.getTime() - queued >= MAX_AGE_MS ? 'age' as const : undefined
  if (reason) {
    const abandoned: Abandoned = { id: job.id, attempts, reason }
    const { error } = await store.done(job.id)
    return error
      ? { revoked: false, abandoned, bookkeepingError: `could not remove abandoned job: ${message(error)}` }
      : { revoked: false, abandoned }
  }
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
    /** Due rows at the end of the run, capped at the batch size plus one. */
    notReached: number
    /** Given up (MAX_ATTEMPTS or MAX_AGE_MS) and deleted in this run. */
    abandoned: number
    bookkeepingErrors: string[]
  }
  /** Each job given up, for the log. Not in the body. */
  abandoned: Abandoned[]
}

/** One retry run: the due jobs, one attempt each, inside the deadline. Status 500 when the
 *  database refused any read or record, so the owner's scheduler sees it. */
export async function retryDue(
  store: JobStore, revoke: Revoke,
  { now = () => Date.now(), deadlineMs = BATCH_DEADLINE_MS, attemptBudgetMs = ATTEMPT_BUDGET_MS, limit = BATCH_LIMIT } = {},
): Promise<RunReport> {
  const started = now()
  const body: RunReport['body'] = { revoked: 0, deferred: 0, skipped: 0, notReached: 0, abandoned: 0, bookkeepingErrors: [] }
  const abandoned: Abandoned[] = []
  // Past the age limit, whether or not it was ever tried (a scheduler that stopped for a while).
  const expired = await store.expire(new Date(started - MAX_AGE_MS))
  if (expired.error) body.bookkeepingErrors.push(`could not expire old jobs: ${message(expired.error)}`)
  for (const job of expired.data ?? []) abandoned.push({ id: job.id, attempts: job.attempts, reason: 'age' })
  const { data: jobs, error } = await store.due(new Date(started), limit)
  if (error) {
    body.bookkeepingErrors.push(`could not read due jobs: ${message(error)}`)
    body.abandoned = abandoned.length
    return { status: 500, body, abandoned }
  }
  for (const job of jobs ?? []) {
    if (now() - started > deadlineMs - attemptBudgetMs) break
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
    if (now() - started >= deadlineMs) break
    let failure: string | undefined
    try {
      await revoke(job.refresh_token, job.client_id)
    } catch (error) {
      failure = message(error)
    }
    const result = await settle(store, job, failure, new Date(now()))
    if (result.revoked) body.revoked++
    else if (result.abandoned) abandoned.push(result.abandoned)
    else body.deferred++
    if (result.bookkeepingError) body.bookkeepingErrors.push(`job ${job.id}: ${result.bookkeepingError}`)
  }
  const remaining = await store.due(new Date(now()), limit + 1)
  if (remaining.error) body.bookkeepingErrors.push(`could not check remaining jobs: ${message(remaining.error)}`)
  else body.notReached = remaining.data?.length ?? 0
  body.abandoned = abandoned.length
  if (body.bookkeepingErrors.length > 0) return { status: 500, body, abandoned }
  return { status: body.notReached > 0 ? 503 : 200, body, abandoned }
}

/** Whether `given` is `expected`, in time that doesn't depend on where they differ or on their
 *  lengths: both are hashed (SHA-256) and the digests compared byte by byte without stopping early.
 *  For the service-role key, so the time a refusal takes leaks nothing about it. */
export async function sameSecret(given: string, expected: string): Promise<boolean> {
  if (expected.length === 0) return false
  const encoder = new TextEncoder()
  const [a, b] = await Promise.all([given, expected].map(async (value) =>
    new Uint8Array(await crypto.subtle.digest('SHA-256', encoder.encode(value)))))
  let difference = 0
  for (let i = 0; i < a.length; i++) difference |= a[i] ^ b[i]
  return difference === 0
}

// ---------------------------------------------------------------------------------------------
// Screenshots of deleted accounts' feedback (public.pending_screenshot_deletions): the deletion
// queues the names in SQL, which can't remove a Storage file; this removes them through the
// Storage API, then forgets the names.

export interface ScreenshotStore {
  /** Queued names, the oldest first. */
  queued(limit: number): Promise<Outcome<string[]>>
  /** How many names are queued. */
  count(): Promise<Outcome<number>>
  /** Removes the files from the feedback-screenshots bucket (a name already gone is no error). */
  remove(names: string[]): Promise<Outcome>
  /** Drops the names from the queue. */
  forget(names: string[]): Promise<Outcome>
  /** Records a failed removal on each name and moves it behind every other queued name (its
   *  `queued_at` set to now), to be tried again after them. */
  failed(names: string[], lastError: string): Promise<Outcome>
}

/** Names removed per Storage call. */
export const SCREENSHOT_BATCH = 100
/** No new batch starts with less than this left before the run's deadline: one batch's Storage
 *  call plus its two database calls. */
export const SCREENSHOT_BATCH_BUDGET_MS = 10_000

/** Queues feedback screenshots no feedback row points at, older than a day
 *  (`public.queue_orphan_screenshots`: a standalone install's sweep; under Tower it queues nothing,
 *  Tower's digest owns it). Run before `removeQueuedScreenshots`, so the same pass removes them. */
export interface OrphanSweep {
  queueOrphans(): Promise<Outcome<number>>
}

export async function queueOrphanScreenshots(sweep: OrphanSweep): Promise<{ queued: number; errors: string[] }> {
  const { data, error } = await sweep.queueOrphans()
  if (error) return { queued: 0, errors: [`could not queue orphaned screenshots: ${message(error)}`] }
  return { queued: data ?? 0, errors: [] }
}

export interface ScreenshotRun {
  removed: number
  /** Names still queued when the run stopped: 0 only once the queue was seen empty. Null when
   *  the count itself failed (an error says so). */
  remaining: number | null
  errors: string[]
}

/** Single removals in a row that may fail before the run takes it for a Storage outage and stops
 *  instead of trying every name of the batch on its own, whether or not earlier names went. */
export const SCREENSHOT_OUTAGE_FAILURES = 5

/** Works the queue in batches of `limit` until it is empty, a step fails, or fewer than
 *  `batchBudgetMs` are left before `deadline` (epoch ms). Anything left is counted in `remaining`,
 *  so the caller can report the run as unfinished rather than plain success.
 *
 *  A batch Storage refuses is retried one name at a time, so one bad name doesn't stall the queue:
 *  the names that go are removed and forgotten; one refused on its own gets its error recorded and
 *  moves behind the others (`failed`), and isn't tried again this run. The run stops when only such
 *  names are left, or when `SCREENSHOT_OUTAGE_FAILURES` single removals in a row fail (Storage
 *  went down, even partway through a batch whose first names went; those are still forgotten). */
export async function removeQueuedScreenshots(
  store: ScreenshotStore,
  { limit = SCREENSHOT_BATCH, deadline = Infinity, batchBudgetMs = SCREENSHOT_BATCH_BUDGET_MS, now = () => Date.now() }:
    { limit?: number; deadline?: number; batchBudgetMs?: number; now?: () => number } = {},
): Promise<ScreenshotRun> {
  let removed = 0
  const errors: string[] = []
  const refusedThisRun = new Set<string>()
  const timeLeft = () => now() <= deadline - batchBudgetMs
  run: while (timeLeft()) {
    const { data: queued, error } = await store.queued(limit)
    if (error) {
      errors.push(`could not read queued screenshots: ${message(error)}`)
      break
    }
    if (!queued || queued.length === 0) return { removed, remaining: 0, errors }
    // Names refused earlier this run went to the back; they come round again only once nothing else is left.
    const names = queued.filter((name) => !refusedThisRun.has(name))
    if (names.length === 0) break
    let gone = names
    let outage: string | undefined
    const removal = await store.remove(names)
    if (removal.error) {
      gone = []
      let failedInARow = 0
      for (const name of names) {
        if (!timeLeft()) break
        const single = await store.remove([name])
        if (!single.error) {
          gone.push(name)
          failedInARow = 0
          continue
        }
        failedInARow++
        refusedThisRun.add(name)
        errors.push(`could not remove ${name}: ${message(single.error)}`)
        const record = await store.failed([name], message(single.error))
        if (record.error) {
          errors.push(`could not record screenshot failure: ${message(record.error)}`)
          break run
        }
        if (failedInARow >= SCREENSHOT_OUTAGE_FAILURES) {
          outage = `stopped after ${failedInARow} screenshot removals in a row failed: ${message(removal.error)}`
          break
        }
      }
      if (gone.length === 0) {
        // Not one went: Storage is refusing everything (or the time ran out). Stop on an outage;
        // the refused names are behind the rest, which the next run tries first.
        if (outage) {
          errors.push(outage)
          break
        }
        continue
      }
    }
    removed += gone.length
    const forget = await store.forget(gone)
    if (forget.error) {
      // Removed either way; the names stay queued and are removed again next time, which Storage
      // accepts. Stop, or the next batch would be these names again.
      errors.push(`could not forget removed screenshots: ${message(forget.error)}`)
      break
    }
    if (outage) {
      // Storage went down partway through the batch: what went is forgotten above; stop here
      // rather than work through the rest one refused name at a time.
      errors.push(outage)
      break
    }
  }
  const left = await store.count()
  if (left.error) {
    errors.push(`could not count queued screenshots: ${message(left.error)}`)
    return { removed, remaining: null, errors }
  }
  return { removed, remaining: left.data ?? 0, errors }
}
