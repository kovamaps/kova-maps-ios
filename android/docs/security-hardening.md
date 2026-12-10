# Android security hardening (Dec 2026): what still needs the owner

The app-side changes are on branch `sec/hardening-android`. These steps are live changes the
branch does not (and must not) make itself.

## Release blockers (do these before the Play release that ships this branch)

### B1. Retire the Places/Routes REST key and the Gemini key that older builds shipped
Every Android build before this branch (b2, b3, and any debug APK handed out) carried both in
`BuildConfig`, in DEX: `scripts/check_release_secrets.py release/kova-1.0.0-b3.apk` finds them.
Anyone with one of those files can read the keys, so they must stop working. Rotation is done by
the owner, never by an agent. In this order:

1. **Deploy the proxy.** From kova-web `sec/hardening`:
   `supabase functions deploy google --project-ref <ref>`. Confirm it answers before anything else:
   `curl -s -o /dev/null -w '%{http_code}\n' -X POST https://<ref>.supabase.co/functions/v1/google/places/textsearch -H "apikey: <anon key>" -H "Authorization: Bearer <anon key>" -H 'x-kova-platform: android' -H "x-kova-install: $(uuidgen | tr A-F a-f)" -H 'content-type: application/json' -d '{"textQuery":"coffee"}'`
   must print `200`.
2. **New server keys, held only by the proxy.**
   - Google Cloud Console → APIs & Services → Credentials → **Create credentials → API key**.
     API restriction: **Places API (New)** and **Routes API** only. Application restriction: none
     (server use; add the function's egress IPs if Supabase publishes fixed ones).
     `supabase secrets set GOOGLE_API_KEY=<new> --project-ref <ref>` (the name
     `supabase/functions/google/index.ts` reads).
   - Gemini: Google AI Studio → API keys → **Create API key** (or a Cloud key restricted to the
     **Generative Language API**). `supabase secrets set GEMINI_API_KEY=<new> --project-ref <ref>`.
   - Repeat the step 1 check, and one assistant turn from a build of this branch.
3. **Revoke the old keys.** Cloud Console → Credentials → the old Places/Routes key → **Delete**
   (not only restrict: a restriction can be lifted, a deleted key cannot answer). AI Studio → the
   old Gemini key → **Delete**.
4. **Check the old keys are dead** (from a terminal, with the old values pasted only there):
   `curl -s "https://places.googleapis.com/v1/places:searchText" -H "X-Goog-Api-Key: <old key>" -H "X-Goog-FieldMask: places.id" -H 'content-type: application/json' -d '{"textQuery":"coffee"}'`
   must answer `400` with `API_KEY_INVALID` (or `403` key-deleted), and
   `curl -s "https://generativelanguage.googleapis.com/v1beta/models?key=<old gemini key>"` the same.
   Allow a few minutes after deleting.
5. **Old builds stop asking.** Tower → Android `minimum_version` = this branch's first release
   build. They would fail against dead keys anyway; this shows them the update screen instead.
6. **Every release is scanned, by Gradle.** `:app:checkReleaseScanner` requires a working
   `python3` before release build tasks can produce archives. Every task that writes a release
   archive is finalized by the scan of its output directory, which runs after the last such task
   in the build:
   - `packageRelease` and `assembleRelease` → `:app:scanAssembleReleaseSecrets`
     (`outputs/apk/release`). `installRelease` depends on this scan, so an unscanned APK is never
     installed.
   - `packageReleaseBundle` → `:app:scanPackageReleaseBundleSecrets` (the unsigned
     `intermediates/intermediary_bundle/release`).
   - `signReleaseBundle` and `bundleRelease` → `:app:scanBundleReleaseSecrets`
     (`outputs/bundle/release`).
   - `packageReleaseUniversalApk` → `:app:scanUniversalApkReleaseSecrets`
     (`outputs/apk_from_bundle/release`).

   Each scan runs `scripts/check_release_secrets.py` on every APK and AAB under its directory. A
   finding, or no archive to scan, fails the build. Gradle deletes unverified outputs even when Python cannot start. It reports a Google
   key anywhere except the value of `<meta-data android:name="com.google.android.geo.API_KEY">` in
   the app's own manifest (parsed: binary XML in an APK, aapt2 protobuf in an AAB; a manifest it
   cannot read is reported), a Supabase secret or service_role key, or a Mapbox secret token. The
   allowed Maps key is the one Gradle put in the manifest (`local.properties` first, then the
   environment, trimmed). Output is masked and names no archive or entry, only its kind (dex,
   manifest, resource table...). `scripts/release.sh` runs the self-test first and scans the
   copies again; CI does the same on an unsigned release build (`.github/workflows/android-release-secrets.yml`).
7. Delete `GEMINI_API_KEY` (and any Places key) from every `android/local.properties`, and delete
   the old `release/kova-1.0.0-b2.*` and `b3.*` files once nobody needs them.

### B2. Stop handing every driver's account id to every reader (`traffic_reports.user_id`)
Android does not select `user_id` (it knows its own reports from the ids it filed). iOS
(`sec/hardening`) and web (kova-web `1147bbc`) still select it but only compare it with the
signed-in user and tolerate a masked or missing value. For the shared backend, use the canonical
iOS masking view over the private reports table: `supabase/schema.sql` (the canonical schema shared
with iOS) moves the table to `kova_private.traffic_reports` behind a `security_barrier` view that
shows each caller only their own `user_id`. On a Tower-managed database apply it only after Tower
migration 0027.

*Legacy alternative, superseded by `supabase/schema.sql`:* for a shared project still on the old
public table that cannot take the masking view, the column-grant rollout below works instead. Don't
do both. Its steps, in order:
1. Ship iOS and web builds that stop selecting `user_id` and recognise their own reports from the
   ids they filed (as Android does), or that use the RPC below. Until they do, step 3 makes their
   report queries fail.
2. Give the flag policy a check that does not read the column as the caller (a policy sub-select
   runs with the caller's column privileges):
   ```sql
   create or replace function public.is_own_traffic_report(report uuid)
   returns boolean language sql stable security definer set search_path = '' as $$
       select exists (select 1 from public.traffic_reports where id = report and user_id = auth.uid());
   $$;
   revoke execute on function public.is_own_traffic_report(uuid) from public, anon;
   grant execute on function public.is_own_traffic_report(uuid) to authenticated;

   drop policy if exists "Users flag others' reports" on public.traffic_report_flags;
   create policy "Users flag others' reports" on public.traffic_report_flags
       for insert to authenticated
       with check (auth.uid() = flagged_by and not public.is_own_traffic_report(report_id));
   ```
3. Withhold the column:
   ```sql
   revoke select on public.traffic_reports from anon, authenticated;
   grant select (id, kind, latitude, longitude, created_at) on public.traffic_reports to authenticated;
   ```
   Insert (`with check (auth.uid() = user_id ...)`), delete-own (`using (auth.uid() = user_id)`) and
   `insert ... returning id` keep working: they check the new or own row, not a selected column.
4. Verify as a signed-in test user (SQL editor → "Run as" authenticated, or the REST API):
   `select user_id from public.traffic_reports limit 1;` must fail with `permission denied`;
   `select id, kind from public.traffic_reports limit 1;` must work; filing, flagging someone
   else's report, and deleting your own must still work from all three apps.
5. Try it on a Supabase branch first (`supabase branches create`), never straight on production.

**Blocking a reporter once `user_id` is hidden.** No app can hide "this driver" on the device any
more, because no app is told who filed a report; that is the point. This matches the iOS
`sec/hardening` design (which dropped the device-side "hide this driver" for the same reason). On
Android a report that is not yours offers **Flag**: two flags from different accounts delete it
(`remove_heavily_flagged_report`). Repeat offenders are blocked server-side, from flags, by an
admin: find them with
`select r.user_id, count(*) from public.traffic_report_flags f join kova_private.traffic_reports r on r.id = f.report_id group by 1 order by 2 desc;`
(on a database still on the legacy public table, join `public.traffic_reports` instead; the masking view hides other reporters even from this query)
(service role) and `insert into public.blocked_reporters (user_id, reason) values ('<uuid>', '<why>');`,
after which `is_blocked_reporter()` stops that account filing anything. Your own reports show
**Remove**; a report you filed from another device shows Flag on Android (it is not in this
phone's record), and flagging your own is refused by the policy.

### B3. Apply the sync snapshot version migration before shipping this Android build

The Android client selects `sync_snapshots.version` and conditions updates on the version it pulled.
**Apply kova-web's `supabase/migrations/20261205140000_sync_snapshots_version.sql` before this
Android build ships.** The database sets version 1 on insert and increments it only when a row
changes. This migration works with older clients.

The canonical iOS schema and kova-web's separate `supabase/after-mobile/20261205150000_sync_snapshots_newest_wins.sql`
also describe the `40001` stale-write and `23514` clock-error contract. Follow kova-web's rollout
order for the later trigger, after compatible mobile builds are live. `supabase/schema.sql` is the
canonical schema shared with iOS: it installs the final contract (masking view, newest-wins trigger)
for standalone and shared databases alike. On a Tower-managed database apply it only after Tower
migration 0027, never before. Flagging (`traffic_report_flags`) comes from Tower's migrations; on a
standalone database without Tower, Flag fails.
[Canonical schema](../../supabase/schema.sql)
[Kova web version migration](https://github.com/xDaniel1/kova-web/blob/4621ab23edff5f6f392ef9d68b51785867a31ed9/supabase/migrations/20261205140000_sync_snapshots_version.sql)

## Private places on disk

Favorites, recents, older lists set aside for recovery, and sync bases are sealed in DataStore with
AES-GCM under a device-local Android Keystore key. The associated data binds each value to its
preference key, including the account when applicable. The saved trip uses the same Keystore key
with a separate label and seals the destination, stops, owner and timestamp as one record. Existing
plaintext is replaced on first read. A sealing failure leaves the prior data available for a later
migration attempt. The files remain excluded from backup.

The signed-in account, guest lists, and older set-aside lists are opened independently. A list is
set aside only when its ciphertext can never open: the AES-GCM tag fails (`AEADBadTagException`) or
the value is not a valid envelope (bad prefix, Base64, or length). A Keystore or provider failure is
treated as temporary. That read fails, nothing is moved, and the account switch is retried with
backoff.

Set-aside ciphertext is kept apart, and the Account sheet offers **Try again** and **Discard
unreadable data**. An unreadable account is restored by the next permitted sync pull. Kova leaves its
server copy alone during recovery and resumes local edits after the restored lists have been saved.
**Try again** opens each set-aside batch again, and a batch that opens is put back:

- Guest and older places are added to the current lists.
- An account still waiting for the server gets its own lists and sync base back.
- An account already restored from the server gets only the edits its copy had not synced, through a
  three-way merge against that copy's own base (`SyncSnapshot.restored`). The current lists win
  every conflict. An item changed since that base (added, edited, or deleted, on the server or on
  this phone) keeps its current value. Only items left alone since then take the recovered copy's
  edit, deletion, or addition. The server's base stays, and the next sync pushes the result.

Set-aside data cannot be opened, so Kova cannot tell whether it holds edits the server never got.
Signing out treats each set-aside batch of the account as possibly the only copy. Sign-out stops
with the unsynced-changes confirmation, which says the set-aside data will be deleted, and the data
is removed only after **Sign out anyway**. From the unsynced check until the account leaves the
screen, its lists are read-only (`LocalStore.freeze`), so no edit lands between the count and the
deletion. A failed sign-out makes them editable again. The confirmation carries the lists' revision.
If anything changed after it was shown, or the counts grew, sign-out asks again instead of deleting.
When **Try again** restores recents, duplicates of the same place (title and address) are removed
before sorting by time, so the current entry wins whatever its timestamp. Another account signing in still removes the previous
account's data from the phone, set-aside batches included. That privacy rule is unchanged.

Discarding the ciphertext leaves the server recovery pending. Guest imports, recovery of older
places, **Delete them** for older places (after a confirmation dialog), Try again, and Discard are
all bound to the owner, session, and epoch shown when the action was offered. They are checked again
under the account lock.

If the saved trip cannot be opened or sealed, Kova shows a warning on the map. A record that cannot
be read is removed when it is read, and so is a plaintext record that cannot be migrated. A failed
stop update removes the saved trip because its previous stops are no longer reliable. A stop update
with no record left to update (never saved, expired, or removed) also counts as a failure. The map
warns once per trip.

## Assistant history

A turn that reads favorites or recents stays in the visible transcript. Later requests to Gemini
keep the person's message but replace that turn's tool calls, results, and answer with one redacted
line. The earlier entries are sent again only to a turn whose own words grant every list that turn
read. A tapped confirmation never counts as such a grant. A turn whose request carried such an
earlier span unredacted is itself private for the same lists: its tool calls and answer may quote
them, so they are redacted in later requests on the same terms. A turn that looked up a saved
favorite by name ("take me home") is private for favorites in the same way. The route summary,
distance, and arrival time describe where that favorite is.

A negated message grants no private reads or actions. Negation covers any word ending in "n't"
(don't, can't, won't, mustn't, shan't, ain't, isn't, ...). It also covers the same contractions typed
without the apostrophe, matched as an auxiliary stem plus "nt" (do, ca, wo, would, could, should,
must, need, sha, ai, is, are, was, were, have, has, had, might, may, ought, dare, ...). Further
negations are "do not", "cannot", "never", "not", and similar words. It also
offers no confirmation button for an action the model tried anyway. Before negation is checked, the
message is NFKC-normalised. Apostrophe look-alikes (U+2018, U+2019, U+201B, U+02BC, U+02B9, the
backtick, U+00B4, U+2032, U+FF07) are read as `'`.

Sync treats a `23514` response as a clock error only when its detail contains a valid
`server_time=` timestamp. Other check violations are reported without a clock retry.

## Google keys
1. See **B1** above (rotation is a release blocker).
2. **Restrict the Maps SDK key** (`MAPS_API_KEY`, in the manifest): Android apps
   `com.kovamaps.android` + release SHA-1 `66:49:10:81:7D:A6:EF:EB:77:19:F5:39:CB:EE:C3:43:39:0F:F2:13`
   (+ Play App Signing SHA-1, + debug SHA-1 for development); API restriction Maps SDK for Android only.
3. Deploy kova-web's `google` function from `sec/hardening` (routes `places/*`, `routes`, `gemini`,
   budgets, `x-kova-install` / `x-kova-platform`). Until it is live, this build's place search,
   directions and assistant fail with the proxy's error message.

## Sign-in
4. Publish `https://app.kovamaps.com/.well-known/assetlinks.json` and the `/auth/android` landing
   page, and add `https://app.kovamaps.com/auth/android` to Supabase Auth redirect URLs
   (keep `com.kovamaps.android://login-callback`). Details: `docs/android-app-links.md`.

## Database
5. `traffic_reports.user_id`: see **B2** above (a release blocker).
6. Confirm `public.delete_my_account()` exists in production (iOS `supabase/schema.sql`); Android
   account deletion now calls it directly.

## Network
7. **Certificate pinning: not done, on purpose.** The app refuses cleartext everywhere and trusts only
   system CAs in release (`res/xml/network_security_config.xml`), and the build refuses server keys
   (`clientSafe` in `app/build.gradle.kts`). Pinning Supabase (Cloudflare), Google or the CDN would
   break every installed copy the day one of them changes CA. Revisit only if Kova fronts its
   own API on a domain whose certificate it controls; then pin two SPKIs (current + backup) with
   an `expiration` on the pin set.
8. `GEMINI_API_KEY` in `local.properties` is no longer read by the build; delete it once the key
   is rotated (B1).

## Mapbox token
9. `MAPBOX_ACCESS_TOKEN` is a **public** token (`pk.`); the build stops on a secret `sk.` one. It is
   readable in the APK, so it must be worth nothing beyond what it is for:
   - Its own token, used by Android only (not shared with iOS, web or any server job), so it can
     be rotated without touching anything else.
   - Public scopes only (the default `styles:read`, `fonts:read`, `datasets:read`, `vision:read`
     are enough; the app calls only the Map Matching API, which needs no extra scope). No secret
     scopes.
   - Mapbox URL restrictions do not apply to Android apps (no Referer), so watch usage instead:
     Account → Statistics, and set a billing alert. Map Matching is billed per request.
   - Rotate: create a new public token with the same scopes, ship it in a build, raise Tower
     `minimum_version` once that build is the floor, then delete the old token. Rotate at once if
     usage jumps without a matching rise in drives.
