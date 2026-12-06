# Android security hardening (Dec 2026): what still needs the owner

The app-side changes are on branch `sec/hardening-android`. These steps are live changes the
branch does not (and must not) make itself.

## Release blockers (do these before the Play release that ships this branch)

### B1. Rotate the leaked Places/Routes REST key and the Gemini key
Every earlier Android build shipped both in `BuildConfig`; anyone with an old APK can read them.
The proxy holds the only live copy from now on, so rotating breaks nothing in this build.
1. Deploy the `google` function first (step 3 below) and confirm search, directions and Ask Kova
   work on this build.
2. Google Cloud Console → APIs & Services → Credentials → the Places/Routes key → **Regenerate
   key** (or create a new key and delete the old one). Put the new value only in the Supabase
   function secret: `supabase secrets set GOOGLE_API_KEY=<new>` (the name kova-web's
   `supabase/functions/google/index.ts` reads).
   Restrict it: Application restriction **None** (server use) or the proxy's egress IPs if known;
   API restriction **Places API (New)** and **Routes API** only.
3. Same for the Gemini key: Google AI Studio / Cloud Console → delete the old key, create a new one
   restricted to the **Generative Language API**, `supabase secrets set GEMINI_API_KEY=<new>`.
4. Raise Tower `minimum_version` for Android to this build so old APKs stop asking (they would
   now fail anyway: their embedded keys are dead).
5. Delete `GEMINI_API_KEY` (and any Places key) from every `android/local.properties`; the build
   no longer reads them.
6. Check: `unzip -p app-release.apk classes*.dex | strings | grep -E "AIza[0-9A-Za-z_-]{35}"`
   prints only the Maps SDK key (which sits in the manifest, not dex: expect no output).

### B2. Stop handing every driver's account id to every reader (`traffic_reports.user_id`)
Android does not select `user_id` (it knows its own reports from the ids it filed). iOS
(`sec/hardening`) and web (kova-web `1147bbc`) still select it but only compare it with the
signed-in user and tolerate a masked or missing value. Steps, in this order:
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
`select r.user_id, count(*) from public.traffic_report_flags f join public.traffic_reports r on r.id = f.report_id group by 1 order by 2 desc;`
(service role) and `insert into public.blocked_reporters (user_id, reason) values ('<uuid>', '<why>');`,
after which `is_blocked_reporter()` stops that account filing anything. Your own reports show
**Remove**; a report you filed from another device shows Flag on Android (it is not in this
phone's record), and flagging your own is refused by the policy.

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
