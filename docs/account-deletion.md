# Account deletion and Sign in with Apple

Apple asks every app that offers account deletion and Sign in with Apple to also revoke the
app's Apple tokens when an account is deleted
([Apple: revoke tokens](https://developer.apple.com/documentation/sign_in_with_apple/revoke_tokens)).
The signing key needed to do that must never ship in the app, so revoking happens on the server
in the `delete-account` edge function (`supabase/functions/delete-account/index.ts`).

## What the app does

1. Profile → Delete Account. For an account signed in with Apple, the app asks Apple to confirm
   once more (`AppleSignIn.freshAuthorizationCode()`), which yields a single-use authorization
   code that expires after five minutes. Cancelling that sheet cancels the deletion.
2. It calls `delete-account` with the person's session and
   `{ appleAuthorizationCode, appleClientId: <bundle id> }`.
3. The function verifies the caller’s access token with Supabase Auth and takes the user ID,
   session ID and assurance level from that verified token.
   - `authorize_account_deletion` checks that the session is still live before the Apple exchange.
     When Tower requires MFA, members need an AAL2 session backed by a verified, approved factor.
     Rejected sessions receive HTTP 403.
   - exchanges the code with Apple under that bundle id (which must be listed in
     `APPLE_CLIENT_ID`; an unlisted one is refused with 400);
   - verifies the `id_token` Apple returns (signature against Apple's published keys, issuer
     `https://appleid.apple.com`, audience = the bundle id) and that its `sub` is the caller's
     own linked Apple identity. Any failure: 403, nothing deleted or revoked;
   - in **one database transaction** (`delete_account_queuing_revocation`, service role only),
     records the revocation job (the refresh token, in `public.pending_apple_revocations`, which
     the app's roles can't reach) and deletes the account (the rows cascade). The transaction
     rechecks the live session and MFA before any mutation. Both or neither:
     an account is never deleted without a stored job for its Apple grant. Failure: 500,
     nothing deleted;
   - revokes the refresh token (three tries) and removes the job. The job is stored claimed
     for ten minutes, so the retry job leaves it to this request unless the request dies. If
     Apple still can't be reached, the job stays, with its error, for the retry job below. The
     answer is `{ deleted: true, appleRevocation: "done" | "queued" }`, plus
     `queueRecord: "failed"` if the database refused recording the result (the job is still
     stored and comes due when its claim ends).
4. **Until the function is deployed** the call answers 404 and the app runs `delete_my_account`
   itself, which only works for accounts **without** an Apple identity: the schema refuses Apple
   accounts there (42501), so they can only be deleted through the function, with revocation.
5. The app then removes the session from this device and clears the account's local copy, and
   the list from an earlier version if this account was the one it was being offered to.

`delete_my_account` also applies the live-session and Tower MFA checks and deletes only
`auth.uid()`. Tower still prevents deletion of the last owner.

## Owner steps (release blocker for a build that offers Sign in with Apple)

Nothing here is deployed by the app's build or by any script in this repo.

1. **Create a Sign in with Apple key.** developer.apple.com → Certificates, Identifiers &
   Profiles → Keys → +, tick *Sign in with Apple*, Configure → primary App ID
   `com.danielguzman.waypoint.mapbox` (team Q9AGJR7SC5). Download `AuthKey_<KEYID>.p8` (it can
   only be downloaded once) and note the Key ID. Keep the file out of every repo.
2. **Set the function's secrets** (Supabase project "Waypoint iOS"):
   ```sh
   supabase secrets set \
     APPLE_TEAM_ID=Q9AGJR7SC5 \
     APPLE_CLIENT_ID=com.danielguzman.waypoint.mapbox,com.danielguzman.waypoint \
     APPLE_KEY_ID=<KEYID> \
     APPLE_PRIVATE_KEY="$(cat AuthKey_<KEYID>.p8)"
   ```
   `APPLE_CLIENT_ID` lists every bundle id that signs in to the project. The Mapbox (Kova Maps)
   and MapKit apps share it, and a code can only be exchanged under the bundle id it was issued
   to. The app sends its own; an unlisted one is refused.
3. **Apply the schema and deploy the matching function back to back.** Apply
   `supabase/schema.sql` after Tower 0027 on Tower-managed projects, then deploy
   `delete-account` with JWT verification enabled. The new service-only RPC signature
   requires the verified session ID and AAL. During the schema/function version gap,
   the older function cannot delete an account through the retired RPC.
4. **Schedule the retry job.** Run the following POST every five minutes (`*/5 * * * *`). In Supabase
   Cron, set that expression on an HTTP job and store the bearer credential in Vault.
   With an external scheduler, use the scheduler’s secret store for the bearer credential.
   ```sh
   curl --fail-with-body -X POST "$SUPABASE_URL/functions/v1/delete-account" \
     -H "Authorization: Bearer $SUPABASE_SERVICE_ROLE_KEY" -H "Content-Type: application/json" \
     -d '{"retryPending": true}'
   ```
   It tries only the jobs that are due (`next_attempt_at`), one attempt each:
   - each job is **claimed** first (its `next_attempt_at` moved ten minutes ahead, only if no
     other run moved it first), so a run killed mid-attempt doesn't leave it due at once, and
     two runs never try the same job;
   - one Apple refuses waits 5 minutes, then twice as long after each failure, up to a day;
   - every request to Apple times out after 10 seconds, and the run stops claiming jobs after
     35 seconds, leaving the rest for the next run. A shared 50-second timeout bounds the
     retry run’s database and Apple requests;
   - it answers `{ revoked, deferred, skipped, notReached, bookkeepingErrors }`. HTTP **503**
     means the final queue check found due work, including jobs that became due while
     the run was in progress. `notReached` is capped at the batch size plus one. HTTP **500** signals a
     database read, claim, or bookkeeping error. Check the HTTP response status in your
     scheduler’s run history (for `pg_net`, inspect the stored HTTP response).

   `select count(*) from public.pending_apple_revocations` should be 0 most days; rows with a
   growing `attempts` mean Apple refuses the token (check `last_error`). The queue's logic is
   `supabase/functions/delete-account/queue.ts`, tested with
   `node --test supabase/functions/delete-account/queue.test.ts` (Node 22.6 or later).
5. **Check** with a throwaway Apple account on a TestFlight build: delete the account, then
   Settings → [your name] → Sign-In & Security → Sign in with Apple should no longer list Kova
   Maps. The function's logs must show no `Apple revoke failed` line.
6. **Delete the local `.p8`** once it's stored somewhere safe (a password manager).

The iOS app rotates its local place-cache epoch with the persisted account on sign-in, sign-out,
and deletion. Place responses and photos from an earlier epoch are ignored on disk, including
after a restart. If cleanup fails, the pending purge remains recorded and is retried at launch,
on foregrounding, and when protected data becomes available.

The MapKit app (`main`) has its own copy of this function from commit `f4e94e37`, which reads a
single `APPLE_CLIENT_ID`. Deploy only one of the two to the shared project, this one.
