// node --test supabase/functions/delete-account/queue.test.ts
import assert from 'node:assert/strict'
import { test } from 'node:test'
import {
  ATTEMPT_BUDGET_MS, backoffMs, BATCH_DEADLINE_MS, type Job, type JobStore, LEASE_MS, MAX_AGE_MS, MAX_ATTEMPTS,
  queueOrphanScreenshots, removeQueuedScreenshots, retryDue, sameSecret, SCREENSHOT_BATCH, SCREENSHOT_BATCH_BUDGET_MS,
  SCREENSHOT_OUTAGE_FAILURES, type ScreenshotStore, settle,
} from './queue.ts'

/** An in-memory pending_apple_revocations, with switches to make each call fail. */
class FakeStore implements JobStore {
  rows = new Map<string, Job & { last_error?: string }>()
  fail = { due: false, claim: false, done: false, failed: false, expire: false }
  calls: string[] = []
  /** Runs inside `claim`, before it compares: another run getting there first. */
  beforeClaim?: (job: Job) => void

  add(id: string, dueAt: Date, attempts = 0, queuedAt = new Date(T0 - 60 * 60_000)) {
    this.rows.set(id, {
      id, client_id: 'com.example', refresh_token: `rt-${id}`, attempts, next_attempt_at: dueAt.toISOString(),
      created_at: queuedAt.toISOString(),
    })
  }
  async expire(cutoff: Date) {
    this.calls.push('expire')
    if (this.fail.expire) return { error: new Error('expire refused') }
    const gone = [...this.rows.values()].filter((r) => new Date(r.created_at) < cutoff)
    for (const r of gone) this.rows.delete(r.id)
    return { data: gone.map((r) => ({ id: r.id, attempts: r.attempts })) }
  }
  async due(now: Date, limit: number) {
    this.calls.push('due')
    if (this.fail.due) return { error: new Error('read refused') }
    const data = [...this.rows.values()].filter((r) => new Date(r.next_attempt_at) <= now)
      .sort((a, b) => a.next_attempt_at.localeCompare(b.next_attempt_at)).slice(0, limit).map((r) => ({ ...r }))
    return { data }
  }
  async claim(job: Job, until: Date) {
    this.calls.push(`claim ${job.id}`)
    this.beforeClaim?.(job)
    if (this.fail.claim) return { error: new Error('claim refused') }
    const row = this.rows.get(job.id)
    if (!row || row.next_attempt_at !== job.next_attempt_at) return { data: false }
    row.next_attempt_at = until.toISOString()
    return { data: true }
  }
  async done(id: string) {
    this.calls.push(`done ${id}`)
    if (this.fail.done) return { error: new Error('delete refused') }
    this.rows.delete(id)
    return {}
  }
  async failed(id: string, attempts: number, lastError: string, next: Date) {
    this.calls.push(`failed ${id}`)
    if (this.fail.failed) return { error: { code: '42501', message: 'update refused' } }
    const row = this.rows.get(id)!
    Object.assign(row, { attempts, last_error: lastError, next_attempt_at: next.toISOString() })
    return {}
  }
}

const T0 = Date.parse('2026-12-07T12:00:00.000Z')
const clock = (start = T0) => {
  let t = start
  return { now: () => t, advance: (ms: number) => { t += ms } }
}

test('due jobs are claimed before the attempt, then revoked and removed', async () => {
  const store = new FakeStore()
  store.add('a', new Date(T0 - 1000))
  store.add('later', new Date(T0 + 60_000))
  const seenDuringRevoke: string[] = []
  const c = clock()
  const report = await retryDue(store, async (token) => {
    // While Apple is asked, the job is already pushed out by the lease.
    seenDuringRevoke.push(store.rows.get('a')!.next_attempt_at)
    assert.equal(token, 'rt-a')
  }, { now: c.now })
  assert.equal(report.status, 200)
  assert.deepEqual(report.body, { revoked: 1, deferred: 0, skipped: 0, notReached: 0, abandoned: 0, bookkeepingErrors: [] })
  assert.deepEqual(store.calls, ['expire', 'due', 'claim a', 'done a', 'due'])
  assert.equal(seenDuringRevoke[0], new Date(T0 + LEASE_MS).toISOString())
  assert.ok(store.rows.has('later'), 'not due: untouched')
})

test('a job killed mid-attempt is not due again until its lease ends', async () => {
  // The platform kills the run while Apple is being asked: the claim happened, nothing after.
  const store = new FakeStore()
  store.add('a', new Date(T0 - 1000))
  let attempting!: () => void
  const reached = new Promise<void>((resolve) => { attempting = resolve })
  void retryDue(store, () => { attempting(); return new Promise(() => {}) }, { now: clock().now })
  await reached
  assert.equal(store.rows.get('a')!.next_attempt_at, new Date(T0 + LEASE_MS).toISOString())
  assert.equal((await store.due(new Date(T0 + LEASE_MS - 1), 50)).data!.length, 0, 'not due again inside the lease')
  assert.equal((await store.due(new Date(T0 + LEASE_MS), 50)).data!.length, 1, 'due again once the lease ends')
})

test('a failed attempt backs off exponentially, capped at a day', async () => {
  assert.equal(backoffMs(1), 5 * 60_000)
  assert.equal(backoffMs(2), 10 * 60_000)
  assert.equal(backoffMs(3), 20 * 60_000)
  assert.equal(backoffMs(20), 24 * 60 * 60_000)
  const store = new FakeStore()
  store.add('a', new Date(T0 - 1000), 2)
  const c = clock()
  const report = await retryDue(store, async () => { throw new Error('Apple revoke failed: 503') }, { now: c.now })
  assert.equal(report.status, 200)
  assert.equal(report.body.deferred, 1)
  const row = store.rows.get('a')!
  assert.equal(row.attempts, 3)
  assert.equal(row.last_error, 'Apple revoke failed: 503')
  assert.equal(row.next_attempt_at, new Date(T0 + 20 * 60_000).toISOString())
})

test('the run stops claiming jobs near its deadline', async () => {
  const store = new FakeStore()
  for (let i = 0; i < 10; i++) store.add(`j${i}`, new Date(T0 - 10_000 + i))
  const c = clock()
  // Every attempt takes 10 s: 50 s deadline, 15 s budget → attempts start at 0, 10, 20, 30 s.
  const report = await retryDue(store, async () => { c.advance(10_000) }, { now: c.now })
  assert.equal(report.body.revoked, 4)
  assert.equal(report.body.notReached, 6)
  assert.equal(report.status, 503)
  assert.ok(c.now() - T0 <= BATCH_DEADLINE_MS, 'finished inside the deadline')
  assert.equal(store.calls.filter((call) => call.startsWith('claim')).length, 4, 'nothing claimed past the cut-off')
  assert.equal(ATTEMPT_BUDGET_MS < BATCH_DEADLINE_MS, true)
})

test('a capped batch signals the remaining due work', async () => {
  const store = new FakeStore()
  for (let i = 0; i < 4; i++) store.add(`j${i}`, new Date(T0 - 1000 + i))
  const report = await retryDue(store, async () => {}, { now: clock().now, limit: 2 })
  assert.equal(report.status, 503)
  assert.equal(report.body.revoked, 2)
  assert.equal(report.body.notReached, 2)
  const drained = await retryDue(store, async () => {}, { now: clock().now, limit: 2 })
  assert.equal(drained.status, 200)
  assert.equal(drained.body.notReached, 0)
})

test('a job that becomes due during a run is reported', async () => {
  const store = new FakeStore()
  store.add('first', new Date(T0))
  store.add('later', new Date(T0 + 1_000))
  const c = clock()
  const report = await retryDue(store, async () => { c.advance(2_000) }, { now: c.now })
  assert.equal(report.status, 503)
  assert.equal(report.body.revoked, 1)
  assert.equal(report.body.notReached, 1)
})

test('failure to read remaining work is a scheduler error', async () => {
  const store = new FakeStore()
  store.add('a', new Date(T0))
  const report = await retryDue(store, async () => { store.fail.due = true }, { now: clock().now })
  assert.equal(report.status, 500)
  assert.equal(report.body.revoked, 1)
  assert.match(report.body.bookkeepingErrors[0], /could not check remaining jobs/)
})

test('a job another run claimed first is skipped', async () => {
  const store = new FakeStore()
  store.add('a', new Date(T0 - 1000))
  store.beforeClaim = (job) => { store.rows.get(job.id)!.next_attempt_at = new Date(T0 + 1).toISOString() }
  let revoked = 0
  const report = await retryDue(store, async () => { revoked++ }, { now: clock().now })
  assert.equal(revoked, 0)
  assert.equal(report.body.skipped, 1)
  assert.equal(report.status, 200)
})

test('database errors are reported and make the run fail', async () => {
  for (const which of ['claim', 'done', 'failed'] as const) {
    const store = new FakeStore()
    store.add('a', new Date(T0 - 1000))
    store.fail[which] = true
    const report = await retryDue(store, async () => { if (which === 'failed') throw new Error('Apple down') }, { now: clock().now })
    assert.equal(report.status, 500, which)
    assert.equal(report.body.bookkeepingErrors.length, 1, which)
    assert.match(report.body.bookkeepingErrors[0], which === 'claim' ? /claim refused/ : which === 'done' ? /delete refused/ : /update refused/)
  }
  const store = new FakeStore()
  store.fail.due = true
  const report = await retryDue(store, async () => {}, { now: clock().now })
  assert.equal(report.status, 500)
  assert.match(report.body.bookkeepingErrors[0], /read refused/)
})

test('settle records the inline attempt and says when the record failed', async () => {
  const store = new FakeStore()
  store.add('a', new Date(T0 + LEASE_MS))
  const job = { ...store.rows.get('a')! }
  assert.deepEqual(await settle(store, job, undefined, new Date(T0)), { revoked: true })
  assert.equal(store.rows.has('a'), false)
  store.add('b', new Date(T0 + LEASE_MS))
  store.fail.failed = true
  const result = await settle(store, { ...store.rows.get('b')! }, 'Apple down', new Date(T0))
  assert.equal(result.revoked, false)
  assert.match(result.bookkeepingError ?? '', /update refused/)
  assert.ok(store.rows.has('b'), 'still stored, due when its lease ends')
})

test('a job that keeps failing is given up at the attempt limit: its row and token are deleted', async () => {
  const store = new FakeStore()
  store.add('a', new Date(T0 - 1000), MAX_ATTEMPTS - 2)
  store.add('b', new Date(T0 - 1000), MAX_ATTEMPTS - 1)
  const report = await retryDue(store, async () => { throw new Error('Apple revoke failed: 400') }, { now: clock().now })
  assert.equal(report.status, 200)
  assert.equal(report.body.deferred, 1)
  assert.equal(report.body.abandoned, 1)
  assert.deepEqual(report.abandoned, [{ id: 'b', attempts: MAX_ATTEMPTS, reason: 'attempts' }])
  assert.ok(store.rows.has('a'), 'below the limit: retried later')
  assert.equal(store.rows.has('b'), false, 'given up: the refresh token is gone')
  assert.equal(JSON.stringify(report).includes('rt-'), false, 'no token in the report')
})

test('a job older than the age limit is given up on its next failure, or swept unattempted', async () => {
  const store = new FakeStore()
  // Queued 30 days ago less a minute: due, tried, fails after the limit has passed.
  store.add('tried', new Date(T0 - 1000), 3, new Date(T0 - MAX_AGE_MS + 60_000))
  const c = clock()
  const report = await retryDue(store, async () => { c.advance(2 * 60_000); throw new Error('Apple down') }, { now: c.now })
  assert.deepEqual(report.abandoned, [{ id: 'tried', attempts: 4, reason: 'age' }])
  assert.equal(store.rows.size, 0)

  // Never reached (a scheduler that stopped): deleted by the sweep at the start of the run.
  const swept = new FakeStore()
  swept.add('stale', new Date(T0 + 60_000), 7, new Date(T0 - MAX_AGE_MS - 1))
  swept.add('fresh', new Date(T0 + 60_000), 0, new Date(T0 - 1000))
  const sweepReport = await retryDue(swept, async () => {}, { now: clock().now })
  assert.deepEqual(sweepReport.abandoned, [{ id: 'stale', attempts: 7, reason: 'age' }])
  assert.equal(sweepReport.body.abandoned, 1)
  assert.deepEqual([...swept.rows.keys()], ['fresh'])
  assert.equal(sweepReport.status, 200)

  const failing = new FakeStore()
  failing.fail.expire = true
  const failed = await retryDue(failing, async () => {}, { now: clock().now })
  assert.equal(failed.status, 500)
  assert.match(failed.body.bookkeepingErrors[0], /expire refused/)
})

test('a successful revocation is never counted as abandoned, whatever its age', async () => {
  const store = new FakeStore()
  store.add('a', new Date(T0 - 1000), MAX_ATTEMPTS - 1, new Date(T0 - MAX_AGE_MS + 1000))
  const job = { ...store.rows.get('a')! }
  assert.deepEqual(await settle(store, job, undefined, new Date(T0 + 5000)), { revoked: true })
})

/** An in-memory pending_screenshot_deletions plus the bucket. */
class FakeScreenshots implements ScreenshotStore {
  queue: string[] = []
  bucket = new Set<string>()
  errors = new Map<string, string>()
  fail = { queued: false, remove: false, forget: false, count: false }
  /** Names Storage refuses: a call that includes one is refused whole. */
  refuse = new Set<string>()
  removeCalls = 0
  /** Runs after each Storage call: time passing. */
  afterRemove?: () => void
  async queued(limit: number) {
    if (this.fail.queued) return { error: new Error('read refused') }
    return { data: this.queue.slice(0, limit) }
  }
  async count() {
    if (this.fail.count) return { error: new Error('count refused') }
    return { data: this.queue.length }
  }
  async remove(names: string[]) {
    this.removeCalls++
    this.afterRemove?.()
    if (this.fail.remove) return { error: { message: 'Storage unavailable' } }
    const refused = names.find((name) => this.refuse.has(name))
    if (refused) return { error: { message: `cannot remove ${refused}` } }
    for (const name of names) this.bucket.delete(name)
    return {}
  }
  async forget(names: string[]) {
    if (this.fail.forget) return { error: new Error('delete refused') }
    this.queue = this.queue.filter((name) => !names.includes(name))
    return {}
  }
  async failed(names: string[], lastError: string) {
    for (const name of names) this.errors.set(name, lastError)
    // queued_at pushed to now: behind every other name.
    this.queue = [...this.queue.filter((name) => !names.includes(name)), ...names.filter((name) => this.queue.includes(name))]
    return {}
  }
}

test('queued screenshots are removed from Storage, then forgotten', async () => {
  const store = new FakeScreenshots()
  store.queue = ['a.jpg', 'b.jpg', 'c.jpg']
  store.bucket = new Set(['a.jpg', 'b.jpg', 'other.jpg'])
  assert.deepEqual(await removeQueuedScreenshots(store, { limit: 2 }), { removed: 3, remaining: 0, errors: [] },
    'batch after batch; c.jpg, already gone, is fine')
  assert.deepEqual(store.queue, [])
  assert.deepEqual([...store.bucket], ['other.jpg'])
  assert.equal(store.removeCalls, 2)
  assert.deepEqual(await removeQueuedScreenshots(store, { limit: 2 }), { removed: 0, remaining: 0, errors: [] })
})

test('a full standalone sweep (500 names) is drained in one run, not one batch', async () => {
  const store = new FakeScreenshots()
  store.queue = Array.from({ length: 500 }, (_, i) => `${i}.jpg`)
  store.bucket = new Set(store.queue)
  const result = await removeQueuedScreenshots(store, { deadline: T0 + BATCH_DEADLINE_MS, now: () => T0 })
  assert.deepEqual(result, { removed: 500, remaining: 0, errors: [] })
  assert.equal(store.removeCalls, 500 / SCREENSHOT_BATCH)
  assert.equal(store.bucket.size, 0)
})

test('a run out of time stops between batches and reports what is left', async () => {
  const store = new FakeScreenshots()
  store.queue = Array.from({ length: 500 }, (_, i) => `${i}.jpg`)
  let clock = T0
  store.afterRemove = () => { clock += 15_000 }
  const deadline = T0 + BATCH_DEADLINE_MS
  const result = await removeQueuedScreenshots(store, { deadline, now: () => clock })
  // Batches start at T0, +15 s and +30 s; at +45 s fewer than SCREENSHOT_BATCH_BUDGET_MS are left.
  assert.ok(deadline - (T0 + 45_000) < SCREENSHOT_BATCH_BUDGET_MS)
  assert.deepEqual(result, { removed: 300, remaining: 200, errors: [] })
  const late = await removeQueuedScreenshots(store, { deadline, now: () => deadline })
  assert.deepEqual(late, { removed: 0, remaining: 200, errors: [] }, 'no time: nothing tried, still counted')
})

test('a deadline one batch budget away runs exactly one batch (the deletion request)', async () => {
  const store = new FakeScreenshots()
  store.queue = Array.from({ length: 250 }, (_, i) => `${i}.jpg`)
  let clock = T0
  store.afterRemove = () => { clock += 1 }
  const result = await removeQueuedScreenshots(store, { deadline: T0 + SCREENSHOT_BATCH_BUDGET_MS, now: () => clock })
  assert.deepEqual(result, { removed: SCREENSHOT_BATCH, remaining: 150, errors: [] })
})

test('a count that fails leaves the remainder unknown, never zero', async () => {
  const store = new FakeScreenshots()
  store.queue = ['a.jpg', 'b.jpg']
  store.fail.count = true
  const result = await removeQueuedScreenshots(store, { limit: 1, deadline: T0, batchBudgetMs: 0, now: () => T0 + 1 })
  assert.equal(result.remaining, null)
  assert.match(result.errors[0], /count refused/)
})

test('a refused removal keeps the names queued with the error', async () => {
  const store = new FakeScreenshots()
  store.queue = ['a.jpg']
  store.bucket = new Set(['a.jpg'])
  store.fail.remove = true
  const result = await removeQueuedScreenshots(store)
  assert.equal(result.removed, 0)
  assert.match(result.errors[0], /Storage unavailable/)
  assert.deepEqual(store.queue, ['a.jpg'])
  assert.equal(store.errors.get('a.jpg'), 'Storage unavailable')
  assert.equal(store.removeCalls, 2, 'the batch, then the name on its own; not again this run')
  assert.equal(result.remaining, 1)
  store.fail.remove = false
  store.fail.forget = true
  const forgotten = await removeQueuedScreenshots(store)
  assert.equal(forgotten.removed, 1)
  assert.equal(store.bucket.size, 0)
  assert.match(forgotten.errors[0], /could not forget/)
  assert.equal(store.removeCalls, 3, 'a failed forget stops the pass')
})

test('one name Storage refuses does not stall the rest of the queue', async () => {
  const store = new FakeScreenshots()
  store.queue = ['a.jpg', 'bad.jpg', 'b.jpg', 'c.jpg']
  store.bucket = new Set(store.queue)
  store.refuse.add('bad.jpg')
  const result = await removeQueuedScreenshots(store, { limit: 4 })
  assert.equal(result.removed, 3, 'the others in the refused batch went, one at a time')
  assert.equal(result.remaining, 1)
  assert.deepEqual(store.queue, ['bad.jpg'])
  assert.deepEqual([...store.bucket], ['bad.jpg'])
  assert.equal(store.errors.get('bad.jpg'), 'cannot remove bad.jpg', 'its last_error is recorded')
  assert.equal(result.errors.length, 1)
  assert.match(result.errors[0], /bad\.jpg/)
  assert.equal(store.removeCalls, 1 + 4, 'the batch once, then each name once; the bad one not retried this run')
})

test('a name that keeps failing moves behind the others, which keep draining', async () => {
  const store = new FakeScreenshots()
  store.queue = ['bad.jpg', 'a.jpg', 'b.jpg']
  store.bucket = new Set(store.queue)
  store.refuse.add('bad.jpg')
  const first = await removeQueuedScreenshots(store, { limit: 1 })
  assert.equal(first.removed, 2)
  assert.deepEqual(store.queue, ['bad.jpg'])
  // Next run: newly queued names go ahead of the one that keeps failing.
  store.queue.push('c.jpg')
  store.bucket.add('c.jpg')
  await store.failed(['bad.jpg'], 'cannot remove bad.jpg')
  assert.deepEqual(store.queue, ['c.jpg', 'bad.jpg'], 'queued_at pushed back on each failure')
  const second = await removeQueuedScreenshots(store, { limit: 1 })
  assert.equal(second.removed, 1)
  assert.deepEqual(store.queue, ['bad.jpg'])
  assert.equal(second.remaining, 1)
})

test('a Storage outage stops after a few single failures instead of trying the whole batch', async () => {
  const store = new FakeScreenshots()
  store.queue = Array.from({ length: 50 }, (_, i) => `${i}.jpg`)
  store.fail.remove = true
  const result = await removeQueuedScreenshots(store)
  assert.equal(result.removed, 0)
  assert.equal(store.removeCalls, 1 + SCREENSHOT_OUTAGE_FAILURES)
  assert.equal(result.remaining, 50)
  assert.match(result.errors.at(-1)!, /in a row failed/)
  assert.deepEqual(store.queue.slice(-SCREENSHOT_OUTAGE_FAILURES), ['0.jpg', '1.jpg', '2.jpg', '3.jpg', '4.jpg'],
    'the ones tried went behind the rest')
})

test('an outage partway through a batch stops after a few failures in a row, keeping what went', async () => {
  const store = new FakeScreenshots()
  store.queue = Array.from({ length: 50 }, (_, i) => `${i}.jpg`)
  store.bucket = new Set(store.queue)
  store.refuse.add('0.jpg') // refuses the batch, so each name is tried on its own
  // Storage goes down after the batch and three single removals (0.jpg refused, 1.jpg and 2.jpg gone).
  store.afterRemove = () => { if (store.removeCalls > 4) store.fail.remove = true }
  const result = await removeQueuedScreenshots(store)
  assert.equal(result.removed, 2, 'the names that went before the outage')
  assert.equal(store.removeCalls, 1 + 3 + SCREENSHOT_OUTAGE_FAILURES,
    'the batch, three singles, then five failures in a row and a stop, not the other 42 names')
  assert.ok(!store.queue.includes('1.jpg') && !store.queue.includes('2.jpg'), 'what went is forgotten')
  assert.equal(result.remaining, 48)
  assert.match(result.errors.at(-1)!, /stopped after 5 screenshot removals in a row failed/)
})

test('the service-role key is compared as a whole, of any length', async () => {
  assert.equal(await sameSecret('service-key', 'service-key'), true)
  assert.equal(await sameSecret('service-kez', 'service-key'), false)
  assert.equal(await sameSecret('service-key-longer', 'service-key'), false)
  assert.equal(await sameSecret('', 'service-key'), false)
  assert.equal(await sameSecret('', ''), false, 'an unset key never matches')
})

test('orphaned screenshots are queued, then removed in the same pass', async () => {
  const store = new FakeScreenshots()
  store.bucket = new Set(['orphan.jpg', 'kept.jpg'])
  const sweep = { async queueOrphans() { store.queue.push('orphan.jpg'); return { data: 1 } } }
  assert.deepEqual(await queueOrphanScreenshots(sweep), { queued: 1, errors: [] })
  assert.deepEqual(await removeQueuedScreenshots(store), { removed: 1, remaining: 0, errors: [] })
  assert.deepEqual([...store.bucket], ['kept.jpg'])
})

test('a failed orphan sweep is reported, and the queue is still worked', async () => {
  const result = await queueOrphanScreenshots({ async queueOrphans() { return { error: new Error('rpc refused') } } })
  assert.equal(result.queued, 0)
  assert.match(result.errors[0], /rpc refused/)
})
