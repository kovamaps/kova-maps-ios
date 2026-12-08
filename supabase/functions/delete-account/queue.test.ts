// node --test supabase/functions/delete-account/queue.test.ts
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { ATTEMPT_BUDGET_MS, backoffMs, BATCH_DEADLINE_MS, type Job, type JobStore, LEASE_MS, retryDue, settle } from './queue.ts'

/** An in-memory pending_apple_revocations, with switches to make each call fail. */
class FakeStore implements JobStore {
  rows = new Map<string, Job & { last_error?: string }>()
  fail = { due: false, claim: false, done: false, failed: false }
  calls: string[] = []
  /** Runs inside `claim`, before it compares: another run getting there first. */
  beforeClaim?: (job: Job) => void

  add(id: string, dueAt: Date, attempts = 0) {
    this.rows.set(id, { id, client_id: 'com.example', refresh_token: `rt-${id}`, attempts, next_attempt_at: dueAt.toISOString() })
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
  assert.deepEqual(report.body, { revoked: 1, deferred: 0, skipped: 0, notReached: 0, bookkeepingErrors: [] })
  assert.deepEqual(store.calls, ['due', 'claim a', 'done a', 'due'])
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
