-- Run this in your Supabase project's SQL editor (Project -> SQL Editor -> New query). Safe to
-- run again: every statement is guarded, and it all applies in one transaction, so a failure
-- leaves the project as it was (the checks at the end refuse a result that leaks reporters).
-- Backs Waypoint's account sync: one row per signed-in user, holding their whole Favorites +
-- Recents snapshot as JSON. See Waypoint/Services/SupabaseBackend.swift and SyncCoordinator.swift.

begin;

create table if not exists public.sync_snapshots (
    user_id uuid primary key references auth.users (id) on delete cascade,
    favorites jsonb not null default '[]'::jsonb,
    recents jsonb not null default '[]'::jsonb,
    updated_at timestamptz not null default now()
);

alter table public.sync_snapshots enable row level security;

-- Each user can only ever read or write their own row — enforced in Postgres, not just in the app.
drop policy if exists "Users manage their own sync snapshot" on public.sync_snapshots;
create policy "Users manage their own sync snapshot"
    on public.sync_snapshots
    for all
    using (auth.uid() = user_id)
    with check (auth.uid() = user_id);

-- Also required, outside this file, before Sign in with Apple works end-to-end:
--   1. Supabase dashboard -> Authentication -> Providers -> Apple -> enable it.
--      (Client ID = your app's bundle ID, com.danielguzman.waypoint.mapbox; Supabase's native
--      `signInWithIdToken` flow doesn't need the Services ID / key pair that web Sign in with
--      Apple normally requires.)
--   2. Xcode -> Waypoint target -> Signing & Capabilities -> add "Sign in with Apple".
--      (The entitlement is already in Waypoint.entitlements; Xcode still has to register it
--      with your provisioning profile, which the CLI can't do.)
--   3. Put your project's URL and anon key into Secrets.xcconfig (see Secrets.xcconfig.example).

-- ---------------------------------------------------------------------------
-- Traffic reports: the incident layer behind "Report" during navigation.
--
-- Apple's and Google's incident feeds are readable by their own apps and nothing else, so an
-- app that wants to tell one driver what another just drove into has to keep its own. This is
-- that table. See Waypoint/Services/TrafficReportsService.swift.
-- ---------------------------------------------------------------------------

create table if not exists public.traffic_reports (
    id uuid primary key default gen_random_uuid(),
    user_id uuid not null references auth.users (id) on delete cascade,
    -- Matches ReportedIncident.Kind's raw values: Accident, Hazard, Road Closed, Slow Traffic.
    kind text not null check (kind in ('Accident', 'Hazard', 'Road Closed', 'Slow Traffic', 'Speed Trap')),
    latitude double precision not null check (latitude between -90 and 90),
    longitude double precision not null check (longitude between -180 and 180),
    created_at timestamptz not null default now()
);

-- Everything from here to the sweep note applies only while public.traffic_reports is still this
-- table. Once it's masked behind a view (Tower's 0027, or "Traffic reports, masked" at the end of
-- this file) the table lives in kova_private with its checks, index and access rules, and these
-- statements would fail on the view, so they're skipped.
--
-- A table created before the checks were added keeps its old shape, because "if not exists" skips
-- it. They're added here; the guards make it safe to run again. Any existing row that breaks one
-- needs deleting first.
do $$
begin
    if (select relkind from pg_class where oid = to_regclass('public.traffic_reports')) is distinct from 'r' then
        return;
    end if;
    if not exists (select 1 from pg_constraint where conname = 'traffic_reports_kind_check') then
        alter table public.traffic_reports add constraint traffic_reports_kind_check
            check (kind in ('Accident', 'Hazard', 'Road Closed', 'Slow Traffic', 'Speed Trap'));
    end if;
    if not exists (select 1 from pg_constraint where conname = 'traffic_reports_latitude_check') then
        alter table public.traffic_reports add constraint traffic_reports_latitude_check
            check (latitude between -90 and 90);
    end if;
    if not exists (select 1 from pg_constraint where conname = 'traffic_reports_longitude_check') then
        alter table public.traffic_reports add constraint traffic_reports_longitude_check
            check (longitude between -180 and 180);
    end if;

    -- The app asks for a bounding box of recent reports, so that's what gets indexed.
    create index if not exists traffic_reports_area_idx
        on public.traffic_reports (created_at desc, latitude, longitude);

    alter table public.traffic_reports enable row level security;

    -- Signed-in users see the reports (the masking at the end of this file hides who filed them),
    -- file them only as themselves, and delete only their own.
    drop policy if exists "Signed-in users read all reports" on public.traffic_reports;
    create policy "Signed-in users read all reports"
        on public.traffic_reports for select to authenticated using (true);
    drop policy if exists "Users file their own reports" on public.traffic_reports;
    create policy "Users file their own reports"
        on public.traffic_reports for insert to authenticated with check (auth.uid() = user_id);
    drop policy if exists "Users delete their own reports" on public.traffic_reports;
    create policy "Users delete their own reports"
        on public.traffic_reports for delete to authenticated using (auth.uid() = user_id);
end $$;

-- Reports go stale fast and the app already ignores anything older than two hours. Sweeping them
-- server-side keeps the table from growing forever; run it on a schedule (Database -> Cron) or by
-- hand.
--   delete from public.traffic_reports where created_at < now() - interval '1 day';
-- (Once the reports are masked, sweep the table itself: kova_private.traffic_reports.)

-- ---------------------------------------------------------------------------
-- Feedback: the Profile sheet's "Send Feedback" form (and shake-to-report).
-- See Waypoint/Services/FeedbackService.swift and SupabaseBackend.sendFeedback.
-- For the hosted project's screenshot limits and ownership checks, use Tower migration 0027.
-- Signed-out iOS uploads send the SHA-256 proof digest as Storage user metadata and the
-- one-use proof in the feedback request header. No proof column is needed in this schema.
--
-- Write-only from the app. Anyone, signed in or not, can insert a row; nobody can read, change
-- or delete one through the API. Read reports in the dashboard (Table Editor) or with the
-- service role key, which bypasses RLS.
-- ---------------------------------------------------------------------------

create table if not exists public.feedback (
    -- Generated on the phone so a retried send can't create a duplicate row.
    id uuid primary key default gen_random_uuid(),
    created_at timestamptz not null default now(),
    user_id uuid references auth.users (id) on delete set null,
    -- Matches FeedbackKind's raw values.
    kind text not null check (kind in ('bug', 'idea', 'map_data', 'other')),
    message text not null check (char_length(message) between 1 and 4000),
    contact text check (contact is null or char_length(contact) <= 254),
    -- App version/build, iOS version, device model, renderer, map mode, locale, and an
    -- approximate (2-decimal) location only if the user opted in.
    diagnostics jsonb check (diagnostics is null or pg_column_size(diagnostics) <= 4096),
    -- Object name inside the feedback-screenshots bucket, e.g. '<id>.jpg'.
    screenshot_path text check (screenshot_path is null or char_length(screenshot_path) <= 200)
);

create index if not exists feedback_created_idx on public.feedback (created_at desc);

alter table public.feedback enable row level security;

-- Insert only. A signed-in sender may only attribute a report to themselves; a signed-out one
-- must leave user_id empty. No select/update/delete policies exist, so those are denied.
-- A report attributed to an account may only point at a screenshot that account uploaded
-- (Storage records it as the object's owner): deleting the account removes the screenshots its
-- reports point at, so a report naming someone else's upload would have that removed too.
-- (kova_private.forget_account_feedback, below, checks the owner again at deletion.)
-- A report with no account (signed out, or a signed-in sender leaving user_id empty) may only
-- point at its own '<id>.jpg', uploaded signed out (no owner recorded) with the digest of the
-- one-use proof the insert carries in its x-kova-screenshot-proof header, as Tower 0027's bind
-- trigger requires: an anonymous report can't claim anyone else's screenshot. Storage's row-level
-- security hides objects from the app, so the checks are definer functions, in Tower's
-- kova_policy schema for policy helpers. Under Tower, 0027's policy and trigger apply instead.
do $feedback$ begin
    if to_regprocedure('kova_private.api_grants()') is null then
        create schema if not exists kova_policy;
        revoke all on schema kova_policy from public;
        grant usage on schema kova_policy to anon, authenticated, service_role;
        create or replace function kova_policy.feedback_screenshot_uploaded_by_caller(object_name text)
        returns boolean
        language plpgsql
        stable
        security definer
        set search_path = ''
        as $fn$
        declare
            owned boolean := false;
        begin
            if auth.uid() is null or object_name is null or to_regclass('storage.objects') is null then
                return false;
            end if;
            execute $q$select exists (select 1 from storage.objects o
                        where o.bucket_id = 'feedback-screenshots' and o.name = $1
                          and coalesce(nullif(to_jsonb(o) ->> 'owner_id', ''), nullif(to_jsonb(o) ->> 'owner', '')) = $2)$q$
                into owned using object_name, auth.uid()::text;
            return owned;
        end;
        $fn$;
        revoke all on function kova_policy.feedback_screenshot_uploaded_by_caller(text) from public;
        grant execute on function kova_policy.feedback_screenshot_uploaded_by_caller(text) to anon, authenticated;

        -- A signed-out report's own screenshot: '<feedback id>.jpg', stored with no uploader and the
        -- digest of the proof this request carries (SupabaseBackend.sendFeedback).
        create or replace function kova_policy.feedback_screenshot_proven_anonymous(object_name text, feedback_id uuid)
        returns boolean
        language plpgsql
        stable
        security definer
        set search_path = ''
        as $fn$
        declare
            proof text;
            proven boolean := false;
        begin
            if object_name is null or feedback_id is null or to_regclass('storage.objects') is null
               or object_name <> lower(feedback_id::text) || '.jpg' then
                return false;
            end if;
            begin
                proof := nullif(trim(nullif(current_setting('request.headers', true), '')::json ->> 'x-kova-screenshot-proof'), '');
            exception when others then
                return false;
            end;
            if proof is null or proof !~ '^[0-9a-f]{32}$' then
                return false;
            end if;
            execute $q$select exists (select 1 from storage.objects o
                        where o.bucket_id = 'feedback-screenshots' and o.name = $1
                          and coalesce(nullif(to_jsonb(o) ->> 'owner_id', ''), nullif(to_jsonb(o) ->> 'owner', '')) is null
                          and to_jsonb(o) -> 'user_metadata' ->> 'kova_feedback_proof'
                              = encode(sha256(convert_to($2, 'UTF8')), 'hex'))$q$
                into proven using object_name, proof;
            return proven;
        end;
        $fn$;
        revoke all on function kova_policy.feedback_screenshot_proven_anonymous(text, uuid) from public;
        grant execute on function kova_policy.feedback_screenshot_proven_anonymous(text, uuid) to anon, authenticated;

        drop policy if exists "Anyone can send feedback" on public.feedback;
        create policy "Anyone can send feedback"
            on public.feedback
            for insert
            to anon, authenticated
            with check (
                (user_id is null or user_id = auth.uid())
                and (screenshot_path is null
                     or (user_id is not null and kova_policy.feedback_screenshot_uploaded_by_caller(screenshot_path))
                     or (user_id is null and kova_policy.feedback_screenshot_proven_anonymous(screenshot_path, id))));

        -- The app inserts with Prefer: return=minimal, so it never needs SELECT. Belt and braces:
        revoke select, update, delete on public.feedback from anon, authenticated;
    end if;
end $feedback$;

-- Screenshots: a private Storage bucket, insert-only from the app.
--   Either create it in the dashboard (Storage -> New bucket -> name "feedback-screenshots",
--   Public OFF, file size limit 5 MB, allowed MIME types image/jpeg) or run:
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('feedback-screenshots', 'feedback-screenshots', false, 5242880, array['image/jpeg'])
on conflict (id) do nothing;

-- Upload only, no reading, overwriting (upsert needs UPDATE) or deleting back.
--
-- Stand-alone, uploads are also capped (kova_private.limit_feedback_screenshot_uploads): each
-- account 10 an hour, and signed-out uploads, which can't be told apart, 30 an hour between
-- them; past that Storage refuses the upload (42501) and the app sends the report without its
-- screenshot. Under Tower, its own upload guard (kova_screenshot_upload, with per-caller and
-- pooled hourly and daily ceilings) applies instead: this trigger isn't installed, and one left
-- from before Tower stands aside.
-- Known limits of the stand-alone cap (no behaviour change; Tower caps this differently): there is
-- no ceiling across accounts, so many accounts can each upload their 10 an hour; and the count is
-- read from storage.objects, so a screenshot removed within the hour (a feedback report deleted,
-- or the orphan sweep) no longer counts against it. It is a brake on one caller, not a total.
create schema if not exists kova_private;
revoke all on schema kova_private from public, anon, authenticated;
-- Standalone limits only. Serialize each sender's quota and use server timestamps.
do $standalone$ begin
    if to_regprocedure('kova_private.api_grants()') is null then
        alter table public.sync_snapshots drop constraint if exists standalone_snapshot_size;
        alter table public.sync_snapshots add constraint standalone_snapshot_size
            check (octet_length(favorites::text) + octet_length(recents::text) <= 1048576) not valid;

        -- Keep quota accounting independent of the optional public attribution.
        -- No feedback ID or message is recorded here.
        create table if not exists kova_private.feedback_quota (
            sender_id uuid references auth.users(id) on delete cascade,
            sent_at timestamptz not null
        );
        revoke all on kova_private.feedback_quota from public, anon, authenticated;
        create index if not exists feedback_quota_expiry on kova_private.feedback_quota(sent_at);

        create or replace function kova_private.limit_feedback_inserts()
        returns trigger language plpgsql volatile security definer set search_path = '' as $body$
        declare
            sender uuid := auth.uid();
        begin
            perform pg_advisory_xact_lock(hashtextextended('feedback:' || coalesce(sender::text, 'anonymous'), 0));
            new.created_at := clock_timestamp();
            delete from kova_private.feedback_quota where sent_at <= new.created_at - interval '1 hour';
            if (select count(*) from kova_private.feedback_quota where sender_id is not distinct from sender)
                >= (case when sender is null then 30 else 10 end) then
                raise exception 'Feedback limit reached' using errcode = '42501';
            end if;
            insert into kova_private.feedback_quota(sender_id, sent_at) values (sender, new.created_at);
            return new;
        end $body$;
        revoke all on function kova_private.limit_feedback_inserts() from public, anon, authenticated;
        drop trigger if exists standalone_feedback_limit on public.feedback;
        create trigger standalone_feedback_limit before insert on public.feedback
            for each row execute function kova_private.limit_feedback_inserts();
    end if;
end $standalone$;

create or replace function kova_private.limit_feedback_screenshot_uploads()
returns trigger
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
    uploader text := coalesce(nullif(to_jsonb(new) ->> 'owner_id', ''), nullif(to_jsonb(new) ->> 'owner', ''));
    recent integer;
begin
    if new.bucket_id is distinct from 'feedback-screenshots'
       or to_regprocedure('kova_private.guard_screenshot_upload()') is not null then
        return new;
    end if;
    -- One count at a time, so two uploads at once can't both take the last slot.
    perform pg_advisory_xact_lock(hashtextextended('kova-standalone-screenshot-uploads', 0));
    execute $q$select count(*) from storage.objects o
                where o.bucket_id = 'feedback-screenshots' and o.created_at > now() - interval '1 hour'
                  and coalesce(nullif(to_jsonb(o) ->> 'owner_id', ''), nullif(to_jsonb(o) ->> 'owner', ''))
                      is not distinct from $1$q$
        into recent using uploader;
    -- Signed out, every upload counts against one pool; an account, against its own.
    if recent >= (case when uploader is null then 30 else 10 end) then
        raise exception 'Screenshot upload limit reached' using errcode = '42501';
    end if;
    return new;
end;
$$;
revoke all on function kova_private.limit_feedback_screenshot_uploads() from public, anon, authenticated;

do $screenshots$ begin
    drop policy if exists "Anyone can upload feedback screenshots" on storage.objects;
    if to_regprocedure('kova_policy.feedback_screenshot_slot_open(text)') is not null then
        -- Keep Tower's ownership/rate gate, including on installs previously overwritten by iOS.
        create policy "Anyone can upload feedback screenshots"
            on storage.objects for insert to anon, authenticated
            with check (bucket_id = 'feedback-screenshots' and kova_policy.feedback_screenshot_slot_open(name));
        drop trigger if exists kova_limit_screenshot_uploads on storage.objects;
    else
        create policy "Anyone can upload feedback screenshots"
            on storage.objects for insert to anon, authenticated
            with check (bucket_id = 'feedback-screenshots'
                and name ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}[.]jpg$');
        drop trigger if exists kova_limit_screenshot_uploads on storage.objects;
        create trigger kova_limit_screenshot_uploads before insert on storage.objects
            for each row when (new.bucket_id = 'feedback-screenshots')
            execute function kova_private.limit_feedback_screenshot_uploads();
    end if;
end $screenshots$;

-- Clean up old screenshots on a schedule if you like; rows keep the path, so delete both:
--   delete from public.feedback where created_at < now() - interval '1 year';
-- Deleting an account deletes the feedback it sent and queues its screenshots for removal
-- (kova_private.forget_account_feedback, below).


-- ---------------------------------------------------------------------------
-- Account deletion: "Delete Account" in the Profile sheet (App Review guideline 5.1.1(v)).
--
-- Runs as the function owner so it may delete from auth.users, which the anon/authenticated
-- roles cannot touch directly. It only ever deletes the caller: auth.uid() is the session's
-- user and nothing else is accepted. The foreign keys above remove the user's sync snapshot
-- and traffic reports (cascade). Their feedback is deleted first, its screenshots queued for
-- removal from Storage (kova_private.forget_account_feedback); signed-out feedback carries no
-- account and can't be found this way.
--
-- Not for Sign in with Apple accounts: Apple asks that deleting one also revokes the app's Apple
-- tokens, which needs the server's Apple key, so those go through the `delete-account` edge
-- function (supabase/functions/delete-account, docs/account-deletion.md). Deploy that function
-- before applying this, or Apple accounts can't be deleted in the meantime.
-- ---------------------------------------------------------------------------

create schema if not exists kova_private;
revoke all on schema kova_private from public, anon, authenticated;

-- Superset of Tower 0027's deletion checks. Keep Tower's factor, approval and member rules
-- in their original functions so that policy changes apply to both deletion paths.
create or replace function kova_private.assert_account_deletion_allowed()
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
    if auth.uid() is null then
        raise exception 'not signed in' using errcode = '42501';
    end if;
    if to_regprocedure('kova_private.session_live()') is not null then
        if not kova_private.session_live() then
            raise exception 'This sign-in has ended: sign in again to delete your account' using errcode = '42501';
        end if;
        if exists (select 1 from public.admin_users a where a.user_id = auth.uid()) and not kova_private.mfa_ok() then
            raise exception 'Enter your two-factor code in Tower before deleting an admin account' using errcode = '42501';
        end if;
    elsif not exists (select 1 from auth.sessions s
                      where s.id::text = auth.jwt()->>'session_id' and s.user_id = auth.uid()) then
        raise exception 'This sign-in has ended: sign in again to delete your account' using errcode = '42501';
    end if;
end;
$$;
revoke all on function kova_private.assert_account_deletion_allowed() from public, anon, authenticated;

-- Screenshots of a deleted account's feedback, still to remove from Storage. SQL can't remove the
-- file: deleting a storage.objects row leaves the object in the bucket (and current Storage
-- refuses direct deletes), so the delete-account function removes these through the Storage API
-- right after a deletion and on each retry run (`{"retryPending": true}`), then drops the row.
-- Holds only object names ('<feedback id>.jpg'). Service role only, like the revocation queue.
create table if not exists public.pending_screenshot_deletions (
    name text primary key,
    queued_at timestamptz not null default now(),
    -- The Storage API's last refusal, if a removal failed; tried again on the next run.
    last_error text
);
alter table public.pending_screenshot_deletions enable row level security;
revoke all on public.pending_screenshot_deletions from public, anon, authenticated;
grant all on public.pending_screenshot_deletions to service_role;

-- Deletes the account's feedback and queues its screenshots: every screenshot Storage records the
-- account as having uploaded (`owner_id`, or the older `owner`). That covers the ones its feedback
-- points at, and one uploaded before its feedback row was written (the app uploads first, then
-- inserts the row) or whose row never arrived. A path its feedback names is queued only if it is the
-- account's own: a report could have been pointed at another person's screenshot (a stand-alone
-- install before the insert policy checked the uploader), and deleting this account must not remove
-- that. Stand-alone, "own" means Storage records this account as the uploader; a bound screenshot
-- with no recorded uploader is left for the orphan sweep (queue_orphan_screenshots), which removes
-- it a day after its report is gone. Under Tower 0027, whose bind trigger only lets a report name
-- `<its own id>.jpg` uploaded for it, such a name is the account's too, unless the file is in
-- Storage without this account as its uploader. With Tower 0027 installed each name is
-- tombstoned first, as admin_delete_feedback does, so it can't be uploaded or bound again and
-- Tower's own cleanup may remove it too. Runs with the request's claims cleared, so Tower's audit
-- trigger keeps no copy of the deleted messages (it logs only an admin caller's edits). An upload
-- that lands after this sweep (in flight during the deletion) has no feedback row, so the orphan
-- sweep below (or Tower's) removes it within a day.
create or replace function kova_private.forget_account_feedback(target uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    bound text[];
    shots text[] := '{}';
    tower boolean := to_regprocedure('kova_private.tombstone_screenshot(text)') is not null;
    shot text;
    -- The request's claims, put back on return. A `set request.jwt.*` clause on the function would need a
    -- superuser on hosted Supabase (42501 for its postgres role), so they are cleared and restored here; if
    -- the body fails, the rollback of its (sub)transaction restores them too.
    saved_claims text := current_setting('request.jwt.claims', true);
    saved_claim text := current_setting('request.jwt.claim', true);
    saved_sub text := current_setting('request.jwt.claim.sub', true);
begin
    perform set_config('request.jwt.claims', '', true), set_config('request.jwt.claim', '', true),
            set_config('request.jwt.claim.sub', '', true);
    -- No early RETURN below: the restore at the end must run (a caller such as delete_my_account reads
    -- auth.uid() again right after this sweep).
    -- Under Tower, the reports' own `<id>.jpg` names (what its bind trigger allows); stand-alone, none.
    with gone as (delete from public.feedback f where f.user_id = target returning f.id, f.screenshot_path)
    select coalesce(array_agg(distinct g.screenshot_path)
                    filter (where tower and g.screenshot_path = g.id::text || '.jpg'), '{}')
      into bound from gone g;
    if to_regclass('storage.objects') is not null then
        -- The account's own uploads, and a bound name only where Storage records no other uploader.
        execute $q$select coalesce(array_agg(distinct o.name::text), '{}') from storage.objects o
                    where o.bucket_id = 'feedback-screenshots'
                      and coalesce(nullif(to_jsonb(o) ->> 'owner_id', ''), nullif(to_jsonb(o) ->> 'owner', '')) = $1$q$
            into strict shots using target::text;
        execute $q$select coalesce(array_agg(b.name), '{}') from unnest($1) as b(name)
                    where not exists (select 1 from storage.objects o
                                       where o.bucket_id = 'feedback-screenshots' and o.name = b.name
                                         and coalesce(nullif(to_jsonb(o) ->> 'owner_id', ''), nullif(to_jsonb(o) ->> 'owner', ''))
                                             is distinct from $2)$q$
            into strict bound using bound, target::text;
    end if;
    shots := array(select distinct unnest(shots || bound));
    foreach shot in array shots loop
        if to_regprocedure('kova_private.tombstone_screenshot(text)') is not null then
            perform kova_private.tombstone_screenshot(shot);
        end if;
        insert into public.pending_screenshot_deletions (name) values (shot) on conflict (name) do nothing;
    end loop;
    perform set_config('request.jwt.claims', coalesce(saved_claims, ''), true),
            set_config('request.jwt.claim', coalesce(saved_claim, ''), true),
            set_config('request.jwt.claim.sub', coalesce(saved_sub, ''), true);
end;
$$;
revoke all on function kova_private.forget_account_feedback(uuid) from public, anon, authenticated;

-- Standalone installs: queues feedback screenshots no feedback row points at, older than a day,
-- for the delete-account worker (`{"retryPending": true}`) to remove through the Storage API.
-- These are uploads whose feedback insert never arrived, including one that landed while its
-- account was being deleted. Same rule as Tower 0027's `storage_orphan_screenshots`. With Tower
-- installed (its tombstones exist) this queues nothing: Tower's daily digest owns the sweep.
-- Service role only. Returns how many names it queued.
create or replace function public.queue_orphan_screenshots(max_rows integer default 500)
returns integer
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
    queued integer := 0;
begin
    if to_regclass('storage.objects') is null
       or to_regprocedure('kova_private.tombstone_screenshot(text)') is not null then
        return 0;
    end if;
    execute $q$insert into public.pending_screenshot_deletions (name)
               select o.name::text from storage.objects o
                where o.bucket_id = 'feedback-screenshots' and o.created_at < now() - interval '1 day'
                  and not exists (select 1 from public.feedback f where f.screenshot_path = o.name)
                order by o.created_at limit $1
               on conflict (name) do nothing$q$
        using least(greatest(coalesce(max_rows, 500), 1), 1000);
    get diagnostics queued = row_count;
    return queued;
end;
$$;
revoke all on function public.queue_orphan_screenshots(integer) from public, anon, authenticated;
grant execute on function public.queue_orphan_screenshots(integer) to service_role;

-- The edge function calls this with claims from the token it verified with Auth.
-- Reuse the check inside the deletion transaction so an intervening revocation is effective.
create or replace function public.authorize_account_deletion(
    target uuid, caller_session_id uuid, caller_aal text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    -- The request's claims, put back on return. A `set request.jwt.*` clause on the function would need a
    -- superuser on hosted Supabase (42501 for its postgres role), so they are cleared and restored here; if
    -- the body fails, the rollback of its (sub)transaction restores them too.
    saved_claims text := current_setting('request.jwt.claims', true);
    saved_claim text := current_setting('request.jwt.claim', true);
    saved_sub text := current_setting('request.jwt.claim.sub', true);
begin
    perform set_config('request.jwt.claim', '', true), set_config('request.jwt.claim.sub', '', true),
            set_config('request.jwt.claims', jsonb_build_object(
                'sub', target, 'session_id', caller_session_id, 'aal', caller_aal)::text, true);
    -- If the check raises, the restore below is skipped, and the target's claims are undone with the aborted
    -- (sub)transaction instead.
    perform kova_private.assert_account_deletion_allowed();
    perform set_config('request.jwt.claims', coalesce(saved_claims, ''), true),
            set_config('request.jwt.claim', coalesce(saved_claim, ''), true),
            set_config('request.jwt.claim.sub', coalesce(saved_sub, ''), true);
end;
$$;
revoke all on function public.authorize_account_deletion(uuid, uuid, text) from public, anon, authenticated;
grant execute on function public.authorize_account_deletion(uuid, uuid, text) to service_role;

-- Keep Tower's locked RPC. The standalone definition also repairs older iOS overlays
-- that had replaced it, using the shared superset of Tower's authorization checks.
-- Tower's is kept only when it locks the account first: the lock comes before its Apple identity
-- check and before its feedback sweep (the same order as below), not merely somewhere in it.
-- Positions are read with comments stripped (`/* */` first, then `--` to the end of the line), so a
-- comment naming the lock ahead of a late real one doesn't pass for it. Block comments nest in
-- PostgreSQL (`/* a /* b */ c */` is one comment), so the innermost ones (no `/*` or `*/` inside)
-- are stripped again and again until none is left. Stripping can only remove code text (a `--` or
-- `/*` inside a string literal), which at worst replaces Tower's with this superset.
do $$
declare
    tower_rpc text := coalesce(pg_get_functiondef(to_regprocedure('public.delete_my_account()')), '');
    stripped text;
    lock_at integer;
    apple_at integer;
    sweep_at integer;
begin
    loop
        stripped := regexp_replace(tower_rpc, '/[*]([^*/]|[*](?!/)|/(?![*]))*[*]/', ' ', 'g');
        exit when stripped = tower_rpc;
        tower_rpc := stripped;
    end loop;
    tower_rpc := regexp_replace(tower_rpc, '--[^\n]*', '', 'g');
    lock_at := regexp_instr(tower_rpc, 'from auth[.]users where id = auth[.]uid[(][)] for update', 1, 1, 0, 'i');
    apple_at := strpos(tower_rpc, 'provider = ''apple''');
    sweep_at := strpos(tower_rpc, 'forget_account_feedback');
    if to_regprocedure('kova_private.session_live()') is not null
       and lock_at > 0 and apple_at > lock_at and sweep_at > lock_at then
        return;
    end if;

    create or replace function public.delete_my_account()
    returns void
    language plpgsql
    security definer
    set search_path = ''
    as $function$
    begin
        perform kova_private.assert_account_deletion_allowed();
        -- Lock the account before reading its identities: linking Apple to it waits on this lock,
        -- so the check below sees every identity the deletion will remove.
        perform 1 from auth.users where id = auth.uid() for update;
        if exists (select 1 from auth.identities where user_id = auth.uid() and provider = 'apple') then
            raise exception 'Sign in with Apple accounts are deleted through the delete-account function'
                using errcode = '42501';
        end if;
        perform kova_private.forget_account_feedback(auth.uid());
        delete from auth.users where id = auth.uid();
    end;
    $function$;
end;
$$;

-- Apple revocations the delete-account function couldn't complete (Apple unreachable) after
-- deleting the account: retried by the function (`{"retryPending": true}` with the service
-- role key; see docs/account-deletion.md). Only the service role reaches it: row-level security
-- with no policy, and no grant to the browser roles.
create table if not exists public.pending_apple_revocations (
    id uuid primary key default gen_random_uuid(),
    client_id text not null,
    refresh_token text not null,
    attempts integer not null default 0,
    last_error text,
    created_at timestamptz not null default now()
);
-- When the retry job next tries a row: now at first, then later after each failure
-- (exponential backoff, capped at a day; `delete-account`'s queue.ts). A job is given up and
-- its row, refresh token included, deleted after 40 failed attempts or 30 days, whichever comes
-- first (queue.ts MAX_ATTEMPTS, MAX_AGE_MS); the function logs it. The person can still remove
-- Kova in Settings -> Apple ID -> Sign in with Apple.
alter table public.pending_apple_revocations add column if not exists next_attempt_at timestamptz not null default now();
create index if not exists pending_apple_revocations_due on public.pending_apple_revocations (next_attempt_at);
alter table public.pending_apple_revocations enable row level security;
revoke all on public.pending_apple_revocations from public, anon, authenticated;
grant all on public.pending_apple_revocations to service_role;

revoke all on function public.delete_my_account() from public;
grant execute on function public.delete_my_account() to authenticated;

-- The delete-account function's deletion (service role only): the account and, for a Sign in
-- with Apple account, the job that revokes Kova's Apple grant, in ONE transaction. Either both
-- happen or neither does, so an account is never deleted without a durable record of the token
-- still to revoke. The function then revokes and removes the job; a job it couldn't finish
-- stays for the retry call (docs/account-deletion.md). Returns the job's id (null without one).
drop function if exists public.delete_account_queuing_revocation(uuid, text, text);
create or replace function public.delete_account_queuing_revocation(
    target uuid, caller_session_id uuid, caller_aal text,
    apple_client_id text default null, apple_refresh_token text default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
    job uuid;
begin
    perform public.authorize_account_deletion(target, caller_session_id, caller_aal);
    if (apple_refresh_token is null) <> (apple_client_id is null) then
        raise exception 'a revocation needs both the client id and the refresh token' using errcode = '22023';
    end if;
    -- Lock the account before reading its identities: linking Apple to it waits on this lock,
    -- so an Apple identity can't arrive between the check and the deletion.
    perform 1 from auth.users where id = target for update;
    if apple_refresh_token is null and exists (
        select 1 from auth.identities where user_id = target and provider = 'apple'
    ) then
        raise exception 'Apple revocation credentials are required' using errcode = '42501';
    end if;
    if apple_refresh_token is not null then
        -- Stored claimed (leased): the function revokes it right after this; the retry run
        -- takes it only if that request dies, once the lease ends.
        insert into public.pending_apple_revocations (client_id, refresh_token, next_attempt_at)
        values (apple_client_id, apple_refresh_token, now() + interval '10 minutes')
        returning id into job;
    end if;
    perform kova_private.forget_account_feedback(target);
    delete from auth.users where id = target;
    if not found then
        raise exception 'no such account' using errcode = 'P0002';
    end if;
    return job;
end;
$$;

revoke all on function public.delete_account_queuing_revocation(uuid, uuid, text, text, text) from public, anon, authenticated;
grant execute on function public.delete_account_queuing_revocation(uuid, uuid, text, text, text) to service_role;

-- An account deleted without either RPC (the dashboard's Delete user, Auth's admin API, a
-- service-role script) would otherwise leave its feedback behind with user_id nulled by the
-- foreign key, message and contact included, and its screenshots in Storage. This trigger runs the
-- same sweep (kova_private.forget_account_feedback) before the row goes; on the RPC paths the sweep
-- has already run and finds nothing new. Same names and body as Tower 0027's, so whichever schema
-- runs last leaves one trigger: under Tower, Tower's is kept as it is.
do $forget$ begin
    if to_regclass('auth.users') is null then
        return;
    end if;
    if to_regprocedure('kova_private.api_grants()') is not null
       and to_regprocedure('kova_private.forget_deleted_account_feedback()') is not null
       and exists (select 1 from pg_trigger t where t.tgrelid = 'auth.users'::regclass
                   and t.tgname = 'kova_forget_feedback' and not t.tgisinternal) then
        return;
    end if;
    create or replace function kova_private.forget_deleted_account_feedback()
    returns trigger language plpgsql security definer set search_path = ''
    as $fn$ begin
        perform kova_private.forget_account_feedback(old.id);
        return old;
    end $fn$;
    revoke all on function kova_private.forget_deleted_account_feedback() from public, anon, authenticated;
    drop trigger if exists kova_forget_feedback on auth.users;
    create trigger kova_forget_feedback before delete on auth.users
        for each row execute function kova_private.forget_deleted_account_feedback();
end $forget$;

-- ---------------------------------------------------------------------------------------------
-- Venues mapped inside: airports, stations and malls with floor plans. The app ships a bundled
-- list and refreshes it from here, so adding a venue is a row, not an app update.
-- `kind` decides how the app treats it: an airport draws Mapbox's floor plans and keeps our
-- OpenStreetMap plan off; anything else draws OpenStreetMap's. `radius_m` is how far from the
-- centre still counts as inside. `sources` notes where the plan comes from, for the nightly
-- job that pre-builds OpenStreetMap plans (see the waypoint-site repo).
create table if not exists public.venues (
    short_name text primary key,
    name text not null,
    latitude double precision not null check (latitude between -90 and 90),
    longitude double precision not null check (longitude between -180 and 180),
    radius_m integer not null check (radius_m between 50 and 5000),
    kind text not null default 'other' check (kind in ('airport', 'station', 'mall', 'other')),
    sources text[] not null default '{osm}',
    enabled boolean not null default true,
    updated_at timestamptz not null default now()
);

alter table public.venues enable row level security;

-- The list is public data; anyone with the app (signed in or not) may read it. Only the
-- dashboard writes it: no insert/update/delete policy for app roles.
drop policy if exists "Anyone reads venues" on public.venues;
create policy "Anyone reads venues"
    on public.venues
    for select
    to anon, authenticated
    using (true);

insert into public.venues (short_name, name, latitude, longitude, radius_m, kind, sources) values
    ('JFK', 'John F. Kennedy International Airport', 40.6440, -73.7830, 1500, 'airport', '{mapbox,osm}'),
    ('LGA', 'LaGuardia Airport', 40.7740, -73.8720, 1300, 'airport', '{mapbox,osm}'),
    ('EWR', 'Newark Liberty International Airport', 40.6900, -74.1790, 1300, 'airport', '{mapbox,osm}'),
    ('MCO', 'Orlando International Airport', 28.4265, -81.3085, 2000, 'airport', '{mapbox,osm}'),
    ('Canal Street', 'Canal Street', 40.7188, -74.0008, 200, 'station', '{osm}'),
    ('Lexington Avenue–59th Street', 'Lexington Avenue–59th Street', 40.7627, -73.9677, 200, 'station', '{osm}'),
    ('Delancey Street–Essex Street', 'Delancey Street–Essex Street', 40.7185, -73.9882, 200, 'station', '{osm}'),
    ('Grand Central', 'Grand Central Terminal', 40.7527, -73.9772, 230, 'station', '{osm}'),
    ('Penn Station', 'Penn Station', 40.7506, -73.9935, 220, 'station', '{osm}'),
    ('Moynihan', 'Moynihan Train Hall', 40.7518, -73.9966, 120, 'station', '{osm}'),
    ('Westfield WTC', 'Westfield World Trade Center', 40.7116, -74.0110, 170, 'mall', '{osm}'),
    ('Brookfield Pl', 'Brookfield Place', 40.7128, -74.0155, 200, 'mall', '{osm}'),
    ('Fulton Center', 'Fulton Center', 40.7104, -74.0089, 90, 'station', '{osm}'),
    ('Hudson Yards', 'The Shops at Hudson Yards', 40.7538, -74.0021, 140, 'mall', '{osm}'),
    ('Port Authority', 'Port Authority Bus Terminal', 40.7570, -73.9912, 160, 'station', '{osm}'),
    ('Columbus Circle', 'The Shops at Columbus Circle', 40.7684, -73.9827, 110, 'mall', '{osm}'),
    ('Macy''s', 'Macy''s Herald Square', 40.7508, -73.9895, 110, 'mall', '{osm}'),
    ('Atlantic Terminal', 'Atlantic Terminal', 40.6843, -73.9772, 150, 'station', '{osm}'),
    ('Jamaica', 'Jamaica Station', 40.6999, -73.8080, 160, 'station', '{osm}'),
    ('Newport Centre', 'Newport Centre', 40.7270, -74.0355, 180, 'mall', '{osm}'),
    ('Roosevelt Field', 'Roosevelt Field', 40.7395, -73.6130, 320, 'mall', '{osm}'),
    ('SI Mall', 'Staten Island Mall', 40.5810, -74.1660, 320, 'mall', '{osm}'),
    -- Airports Mapbox maps inside beyond New York; the app also finds these on its own from
    -- the floor plans, so this is for the directory name and the nightly OpenStreetMap job.
    ('ATL', 'Hartsfield-Jackson Atlanta International Airport', 33.6407, -84.4277, 2500, 'airport', '{mapbox,osm}'),
    ('LAX', 'Los Angeles International Airport', 33.9416, -118.4085, 2200, 'airport', '{mapbox,osm}'),
    ('ORD', 'O''Hare International Airport', 41.9742, -87.9073, 2500, 'airport', '{mapbox,osm}'),
    ('DFW', 'Dallas Fort Worth International Airport', 32.8998, -97.0403, 3000, 'airport', '{mapbox,osm}'),
    ('MIA', 'Miami International Airport', 25.7959, -80.2870, 2000, 'airport', '{mapbox,osm}'),
    ('BOS', 'Boston Logan International Airport', 42.3650, -71.0230, 1300, 'airport', '{osm}'),
    ('SFO', 'San Francisco International Airport', 37.6155, -122.3880, 1300, 'airport', '{osm}'),
    ('Mall of America', 'Mall of America', 44.8549, -93.2422, 380, 'mall', '{osm}'),
    ('King of Prussia', 'King of Prussia', 40.0880, -75.3920, 500, 'mall', '{osm}'),
    ('TPA', 'Tampa International Airport', 27.9755, -82.5332, 1800, 'airport', '{mapbox,osm}'),
    -- Bundled after the 2026-11-23 indoor audit; listed here so the nightly job keeps their CDN cells fresh.
    ('DEN', 'Denver International Airport', 39.8545, -104.6732, 1300, 'airport', '{osm}'),
    ('SEA', 'Seattle-Tacoma International Airport', 47.4439, -122.3006, 850, 'airport', '{osm}'),
    ('MSP', 'Minneapolis-Saint Paul International Airport', 44.8836, -93.2133, 1950, 'airport', '{osm}'),
    ('IAH', 'George Bush Intercontinental Airport', 29.9870, -95.3419, 1200, 'airport', '{osm}'),
    -- The rest of the top US airports OpenStreetMap maps inside, bundled on 2026-11-23 (indoor/experience).
    ('SAN', 'San Diego International Airport', 32.7324, -117.1980, 1050, 'airport', '{osm}'),
    ('IAD', 'Washington Dulles International Airport', 38.9479, -77.4475, 1100, 'airport', '{osm}'),
    ('LAS', 'Harry Reid International Airport', 36.0835, -115.1438, 1300, 'airport', '{osm}'),
    ('SLC', 'Salt Lake City International Airport', 40.7870, -111.9855, 900, 'airport', '{osm}'),
    ('DCA', 'Ronald Reagan Washington National Airport', 38.8525, -77.0429, 900, 'airport', '{osm}'),
    ('HNL', 'Daniel K. Inouye International Airport', 21.3328, -157.9187, 1150, 'airport', '{osm}'),
    ('DTW', 'Detroit Metropolitan Wayne County Airport', 42.2162, -83.3547, 1950, 'airport', '{osm}'),
    ('BWI', 'Baltimore/Washington International Airport', 39.1800, -76.6681, 900, 'airport', '{osm}'),
    ('SJC', 'San José Mineta International Airport', 37.3664, -121.9266, 1000, 'airport', '{osm}'),
    ('SNA', 'John Wayne Airport', 33.6785, -117.8624, 750, 'airport', '{osm}'),
    ('SMF', 'Sacramento International Airport', 38.6937, -121.5906, 700, 'airport', '{osm}'),
    ('PHX', 'Phoenix Sky Harbor International Airport', 33.4359, -112.0030, 1100, 'airport', '{osm}'),
    ('AUS', 'Austin-Bergstrom International Airport', 30.2021, -97.6671, 700, 'airport', '{osm}'),
    ('BNA', 'Nashville International Airport', 36.1304, -86.6693, 900, 'airport', '{osm}'),
    ('PDX', 'Portland International Airport', 45.5894, -122.5936, 800, 'airport', '{osm}'),
    ('RDU', 'Raleigh-Durham International Airport', 35.8764, -78.7927, 750, 'airport', '{osm}'),
    ('MCI', 'Kansas City International Airport', 39.2985, -94.7209, 600, 'airport', '{osm}'),
    ('CLE', 'Cleveland Hopkins International Airport', 41.4094, -81.8395, 800, 'airport', '{osm}'),
    -- Large US malls and stations with their floors mapped, bundled on 2026-11-23 (indoor/experience).
    ('South Coast Plaza', 'South Coast Plaza', 33.6911, -117.8899, 630, 'mall', '{osm}'),
    ('Tysons Corner', 'Tysons Corner Center', 38.9171, -77.2213, 410, 'mall', '{osm}'),
    ('Del Amo', 'Del Amo Fashion Center', 33.8311, -118.3492, 500, 'mall', '{osm}'),
    ('Ala Moana', 'Ala Moana Center', 21.2915, -157.8438, 540, 'mall', '{osm}'),
    ('Fashion Show', 'Fashion Show', 36.1273, -115.1715, 420, 'mall', '{osm}'),
    ('NorthPark', 'NorthPark Center', 32.8685, -96.7734, 360, 'mall', '{osm}'),
    ('Valley Fair', 'Westfield Valley Fair', 37.3253, -121.9454, 390, 'mall', '{osm}'),
    ('Century City', 'Westfield Century City', 34.0588, -118.4190, 380, 'mall', '{osm}'),
    ('Prudential Center', 'Prudential Center', 42.3471, -71.0797, 410, 'mall', '{osm}'),
    ('Pentagon City', 'Fashion Centre at Pentagon City', 38.8634, -77.0605, 310, 'mall', '{osm}'),
    ('Somerset', 'Somerset Collection', 42.5613, -83.1841, 380, 'mall', '{osm}'),
    ('Bellevue Square', 'Bellevue Square', 47.6157, -122.2036, 300, 'mall', '{osm}'),
    ('Denver Union', 'Denver Union Station', 39.7532, -105.0002, 170, 'station', '{osm}'),
    ('DC Union Station', 'Washington Union Station', 38.8976, -77.0062, 220, 'station', '{osm}'),
    ('LA Union Station', 'Los Angeles Union Station', 34.0561, -118.2358, 200, 'station', '{osm}'),
    ('Ogilvie', 'Ogilvie Transportation Center', 41.8825, -87.6405, 150, 'station', '{osm}'),
    -- The remaining large US airports, the biggest US malls and five more stations OpenStreetMap
    -- maps inside, bundled on 2026-11-24 (indoor/more-venues).
    ('PHL', 'Philadelphia International Airport', 39.8774, -75.2441, 1170, 'airport', '{osm}'),
    ('CLT', 'Charlotte Douglas International Airport', 35.2217, -80.9438, 870, 'airport', '{osm}'),
    ('MDW', 'Chicago Midway International Airport', 41.7867, -87.7431, 660, 'airport', '{osm}'),
    ('STL', 'St. Louis Lambert International Airport', 38.7408, -90.3609, 1100, 'airport', '{osm}'),
    ('PIT', 'Pittsburgh International Airport', 40.4956, -80.2453, 680, 'airport', '{osm}'),
    ('IND', 'Indianapolis International Airport', 39.7160, -86.2965, 620, 'airport', '{osm}'),
    ('SJU', 'Luis Muñoz Marín International Airport', 18.4382, -66.0048, 740, 'airport', '{osm}'),
    ('CMH', 'John Glenn Columbus International Airport', 39.9980, -82.8838, 580, 'airport', '{osm}'),
    ('HOU', 'William P. Hobby Airport', 29.6538, -95.2773, 570, 'airport', '{osm}'),
    ('SDF', 'Louisville Muhammad Ali International Airport', 38.1844, -85.7407, 560, 'airport', '{osm}'),
    ('ABQ', 'Albuquerque International Sunport', 35.0429, -106.6168, 1020, 'airport', '{osm}'),
    ('BOI', 'Boise Airport', 43.5683, -116.2213, 490, 'airport', '{osm}'),
    ('TUS', 'Tucson International Airport', 32.1209, -110.9377, 590, 'airport', '{osm}'),
    ('TUL', 'Tulsa International Airport', 36.1909, -95.8888, 520, 'airport', '{osm}'),
    ('DAL', 'Dallas Love Field', 32.8449, -96.8499, 480, 'airport', '{osm}'),
    ('BHM', 'Birmingham-Shuttlesworth International Airport', 33.5620, -86.7525, 520, 'airport', '{osm}'),
    ('MHT', 'Manchester-Boston Regional Airport', 42.9276, -71.4385, 430, 'airport', '{osm}'),
    ('OAK', 'Oakland San Francisco Bay Airport', 37.7113, -122.2135, 640, 'airport', '{osm}'),
    ('SAT', 'San Antonio International Airport', 29.5266, -98.4718, 590, 'airport', '{osm}'),
    ('MSY', 'Louis Armstrong New Orleans International Airport', 29.9950, -90.2567, 630, 'airport', '{osm}'),
    ('MKE', 'Milwaukee Mitchell International Airport', 42.9483, -87.9013, 650, 'airport', '{osm}'),
    ('CVG', 'Cincinnati/Northern Kentucky International Airport', 39.0528, -84.6554, 700, 'airport', '{osm}'),
    ('ONT', 'Ontario International Airport', 34.0604, -117.5949, 1160, 'airport', '{osm}'),
    ('BDL', 'Bradley International Airport', 41.9312, -72.6856, 690, 'airport', '{osm}'),
    ('Southcenter', 'Westfield Southcenter', 47.4589, -122.2584, 330, 'mall', '{osm}'),
    ('Gurnee Mills', 'Gurnee Mills', 42.3893, -87.9576, 610, 'mall', '{osm}'),
    ('Santa Anita', 'The Shops at Santa Anita', 34.1349, -118.0505, 380, 'mall', '{osm}'),
    ('Easton', 'Easton Town Center', 40.0529, -82.9109, 920, 'mall', '{osm}'),
    ('Galleria Roseville', 'Westfield Galleria at Roseville', 38.7739, -121.2696, 390, 'mall', '{osm}'),
    ('Fashion Outlets Chicago', 'Fashion Outlets of Chicago', 41.9751, -87.8671, 260, 'mall', '{osm}'),
    ('Twelve Oaks', 'Twelve Oaks Mall', 42.4921, -83.4697, 400, 'mall', '{osm}'),
    ('Green Hills', 'The Mall at Green Hills', 36.1071, -86.8164, 340, 'mall', '{osm}'),
    ('Chandler Fashion', 'Chandler Fashion Center', 33.3017, -111.8987, 400, 'mall', '{osm}'),
    ('Perimeter Mall', 'Perimeter Mall', 33.9235, -84.3413, 380, 'mall', '{osm}'),
    ('Memorial City', 'Memorial City Mall', 29.7813, -95.5399, 440, 'mall', '{osm}'),
    ('Mayfair', 'Mayfair', 43.0638, -88.0444, 340, 'mall', '{osm}'),
    ('Jordan Creek', 'Jordan Creek Town Center', 41.5696, -93.8046, 290, 'mall', '{osm}'),
    ('Washington Square', 'Washington Square', 45.4500, -122.7805, 290, 'mall', '{osm}'),
    ('Galleria Dallas', 'Galleria Dallas', 32.9302, -96.8196, 290, 'mall', '{osm}'),
    ('Montclair Place', 'Montclair Place', 34.0868, -117.6937, 370, 'mall', '{osm}'),
    ('Clackamas', 'Clackamas Town Center', 45.4358, -122.5733, 590, 'mall', '{osm}'),
    ('Rosedale', 'Rosedale Center', 45.0130, -93.1721, 330, 'mall', '{osm}'),
    ('Eastridge', 'Eastridge', 37.3252, -121.8139, 380, 'mall', '{osm}'),
    ('Springfield TC', 'Springfield Town Center', 38.7745, -77.1744, 260, 'mall', '{osm}'),
    ('Mall in Columbia', 'The Mall in Columbia', 39.2158, -76.8608, 270, 'mall', '{osm}'),
    ('Short Pump', 'Short Pump Town Center', 37.6561, -77.6194, 430, 'mall', '{osm}'),
    ('City Creek', 'City Creek Center', 40.7683, -111.8911, 320, 'mall', '{osm}'),
    ('Arden Fair', 'Arden Fair', 38.6016, -121.4274, 380, 'mall', '{osm}'),
    ('Ross Park', 'Ross Park Mall', 40.5431, -80.0075, 390, 'mall', '{osm}'),
    ('Stonestown', 'Stonestown Galleria', 37.7280, -122.4772, 200, 'mall', '{osm}'),
    ('Hillsdale', 'Hillsdale Shopping Center', 37.5373, -122.3003, 250, 'mall', '{osm}'),
    ('Danbury Fair', 'Danbury Fair', 41.3794, -73.4805, 670, 'mall', '{osm}'),
    ('Fashion Island', 'Fashion Island', 33.6159, -117.8755, 520, 'mall', '{osm}'),
    ('Plaza Bonita', 'Westfield Plaza Bonita', 32.6561, -117.0658, 360, 'mall', '{osm}'),
    ('Ferry Building', 'San Francisco Ferry Building', 37.7955, -122.3934, 200, 'mall', '{osm}'),
    ('Oakridge', 'Westfield Oakridge', 37.2525, -121.8628, 400, 'mall', '{osm}'),
    ('Culver City', 'Westfield Culver City', 33.9856, -118.3932, 360, 'mall', '{osm}'),
    ('Crabtree', 'Crabtree Valley Mall', 35.8405, -78.6800, 390, 'mall', '{osm}'),
    ('Willow Grove', 'Willow Grove Park', 40.1402, -75.1234, 320, 'mall', '{osm}'),
    ('Scottsdale Fashion', 'Scottsdale Fashion Square', 33.5030, -111.9304, 580, 'mall', '{osm}'),
    ('CambridgeSide', 'CambridgeSide', 42.3681, -71.0763, 240, 'mall', '{osm}'),
    ('Beverly Center', 'Beverly Center', 34.0749, -118.3779, 270, 'mall', '{osm}'),
    ('Intl Market Place', 'International Market Place', 21.2784, -157.8263, 130, 'mall', '{osm}'),
    ('Santa Monica Place', 'Santa Monica Place', 34.0136, -118.4938, 250, 'mall', '{osm}'),
    ('Forum Shops', 'The Forum Shops at Caesars', 36.1189, -115.1758, 360, 'mall', '{osm}'),
    ('Providence Place', 'Providence Place', 41.8276, -71.4166, 290, 'mall', '{osm}'),
    ('Walden Galleria', 'Walden Galleria', 42.9138, -78.7621, 360, 'mall', '{osm}'),
    ('Crystals', 'The Shops at Crystals', 36.1077, -115.1745, 220, 'mall', '{osm}'),
    ('CoolSprings', 'CoolSprings Galleria', 35.9573, -86.8140, 380, 'mall', '{osm}'),
    ('Flatiron Crossing', 'Flatiron Crossing', 39.9331, -105.1338, 310, 'mall', '{osm}'),
    ('Royal Hawaiian', 'Royal Hawaiian Center', 21.2784, -157.8288, 220, 'mall', '{osm}'),
    ('Coronado Center', 'Coronado Center', 35.1071, -106.5729, 380, 'mall', '{osm}'),
    ('Woodland Hills', 'Woodland Hills Mall', 36.0633, -95.8819, 540, 'mall', '{osm}'),
    ('Park City Center', 'Park City Center', 40.0672, -76.3390, 430, 'mall', '{osm}'),
    ('Fairfield Commons', 'The Mall at Fairfield Commons', 39.7673, -84.0566, 350, 'mall', '{osm}'),
    ('Boise Towne Square', 'Boise Towne Square', 43.6087, -116.2781, 350, 'mall', '{osm}'),
    ('Pheasant Lane', 'Pheasant Lane Mall', 42.7013, -71.4369, 240, 'mall', '{osm}'),
    ('Dayton Mall', 'Dayton Mall', 39.6340, -84.2205, 440, 'mall', '{osm}'),
    ('Salesforce Transit', 'Salesforce Transit Center', 37.7891, -122.3969, 320, 'station', '{osm}'),
    ('Chicago Union Station', 'Chicago Union Station', 41.8787, -87.6392, 150, 'station', '{osm}'),
    ('South Station', 'South Station', 42.3507, -71.0555, 280, 'station', '{osm}'),
    ('North Station', 'North Station', 42.3663, -71.0621, 190, 'station', '{osm}'),
    ('Back Bay', 'Back Bay Station', 42.3474, -71.0753, 140, 'station', '{osm}'),
    -- An arena whose concourses OSM maps inside (branch indoor/more-mapping).
    ('Capital One Arena', 'Capital One Arena', 38.8981, -77.0210, 150, 'other', '{osm}'),
    -- Florida beyond the three airports Mapbox maps inside: the other airports, the big malls
    -- and the rail stations, in the order the state is being filled in (Orlando and Kissimmee,
    -- Tampa, Miami, Fort Lauderdale and Palm Beach, Jacksonville). Centres and sizes are from
    -- OpenStreetMap; airports are centred on their terminals, not the airfield.
    ('FLL', 'Fort Lauderdale-Hollywood International Airport', 26.0721, -80.144, 900, 'airport', '{osm}'),
    ('JAX', 'Jacksonville International Airport', 30.4928, -81.6862, 600, 'airport', '{osm}'),
    ('PBI', 'Palm Beach International Airport', 26.6881, -80.0906, 450, 'airport', '{osm}'),
    ('RSW', 'Southwest Florida International Airport', 26.5278, -81.7555, 800, 'airport', '{osm}'),
    ('SFB', 'Orlando Sanford International Airport', 28.7759, -81.2439, 468, 'airport', '{osm}'),
    ('SRQ', 'Sarasota Bradenton International Airport', 27.3875, -82.5534, 500, 'airport', '{osm}'),
    ('Florida Mall', 'The Florida Mall', 28.4459, -81.3949, 650, 'mall', '{osm}'),
    ('Millenia', 'The Mall at Millenia', 28.4857, -81.4318, 527, 'mall', '{osm}'),
    ('Disney Springs', 'Disney Springs', 28.3712, -81.5187, 579, 'other', '{osm}'),
    ('ICON Park', 'ICON Park', 28.4432, -81.4686, 200, 'other', '{osm}'),
    ('Vineland Outlets', 'Orlando Vineland Premium Outlets', 28.3877, -81.4927, 547, 'mall', '{osm}'),
    ('Intl Dr Outlets', 'Orlando International Premium Outlets', 28.4751, -81.4515, 350, 'mall', '{osm}'),
    ('LYNX Central', 'LYNX Central Station', 28.5485, -81.3814, 98, 'station', '{osm}'),
    ('Loop Kissimmee', 'The Loop', 28.3448, -81.4222, 336, 'mall', '{osm}'),
    ('Intl Plaza', 'International Plaza and Bay Street', 27.9647, -82.5207, 302, 'mall', '{osm}'),
    ('WestShore Plaza', 'WestShore Plaza', 27.9488, -82.5256, 250, 'mall', '{osm}'),
    ('Tampa Union', 'Tampa Union Station', 27.9527, -82.4505, 80, 'station', '{osm}'),
    ('Aventura Mall', 'Aventura Mall', 25.9571, -80.1427, 537, 'mall', '{osm}'),
    ('Dolphin Mall', 'Dolphin Mall', 25.7878, -80.3807, 408, 'mall', '{osm}'),
    ('Dadeland', 'Dadeland Mall', 25.6907, -80.3125, 347, 'mall', '{osm}'),
    ('Brickell CC', 'Brickell City Centre', 25.7674, -80.1936, 169, 'mall', '{osm}'),
    ('Bayside', 'Bayside Marketplace', 25.7782, -80.1862, 296, 'mall', '{osm}'),
    ('MiamiCentral', 'MiamiCentral Station', 25.7799, -80.1961, 200, 'station', '{osm}'),
    ('Government Ctr', 'Government Center Station', 25.7755, -80.196, 90, 'station', '{osm}'),
    ('Sawgrass Mills', 'Sawgrass Mills', 26.1516, -80.3213, 594, 'mall', '{osm}'),
    ('Galleria FTL', 'The Galleria at Fort Lauderdale', 26.1369, -80.1136, 274, 'mall', '{osm}'),
    ('FTL Brightline', 'Fort Lauderdale Brightline Station', 26.1236, -80.1459, 80, 'station', '{osm}'),
    ('WPB Brightline', 'West Palm Beach Brightline Station', 26.712, -80.0555, 150, 'station', '{osm}'),
    ('Boca Town Ctr', 'Town Center at Boca Raton', 26.365, -80.1333, 548, 'mall', '{osm}'),
    ('Gardens Mall', 'The Gardens Mall', 26.8482, -80.0855, 320, 'mall', '{osm}'),
    ('St Johns TC', 'St. Johns Town Center', 30.2569, -81.5255, 650, 'mall', '{osm}'),
    ('JRTC', 'Jacksonville Regional Transportation Center', 30.329, -81.6722, 200, 'station', '{osm}'),
    -- Second Florida pass (2026-11-11).
    ('PIE', 'St. Pete-Clearwater International Airport', 27.905, -82.6925, 600, 'airport', '{osm}'),
    ('DAB', 'Daytona Beach International Airport', 29.1846, -81.0583, 450, 'airport', '{osm}'),
    ('Convention Ctr', 'Orange County Convention Center', 28.4247, -81.4693, 503, 'other', '{osm}'),
    ('Kissimmee Stn', 'Kissimmee Station', 28.2939, -81.4039, 120, 'station', '{osm}'),
    ('MCO Brightline', 'Orlando Brightline Station', 28.4117, -81.3078, 200, 'station', '{osm}'),
    ('CityWalk', 'Universal CityWalk', 28.4734, -81.4666, 291, 'other', '{osm}'),
    ('Lincoln Road', 'Lincoln Road Mall', 25.7905, -80.1365, 462, 'other', '{osm}'),
    ('Altamonte Mall', 'Altamonte Mall', 28.6663, -81.3779, 452, 'mall', '{osm}'),
    ('Tyrone Square', 'Tyrone Square Mall', 27.7934, -82.733, 402, 'mall', '{osm}'),
    ('Mall at UTC', 'The Mall at University Town Center', 27.3845, -82.453, 250, 'mall', '{osm}'),
    ('Miami Intl Mall', 'Miami International Mall', 25.7868, -80.365, 325, 'mall', '{osm}'),
    -- Theme parks and walking districts: no floor plan, their places are named on the map.
    ('Universal Studios', 'Universal Studios Florida', 28.4772, -81.4692, 647, 'other', '{osm}'),
    ('Islands of Adv', 'Universal Islands of Adventure', 28.4719, -81.4709, 513, 'other', '{osm}'),
    ('Epic Universe', 'Universal Epic Universe', 28.4435, -81.4477, 800, 'other', '{osm}'),
    ('Volcano Bay', 'Universal Volcano Bay', 28.4614, -81.4727, 270, 'other', '{osm}'),
    ('Magic Kingdom', 'Magic Kingdom', 28.4188, -81.5812, 650, 'other', '{osm}'),
    ('EPCOT', 'EPCOT', 28.3747, -81.5494, 800, 'other', '{osm}'),
    ('Hollywood Studios', 'Disney''s Hollywood Studios', 28.3573, -81.5601, 642, 'other', '{osm}'),
    ('Animal Kingdom', 'Disney''s Animal Kingdom', 28.3608, -81.5908, 800, 'other', '{osm}'),
    ('SeaWorld', 'SeaWorld Orlando', 28.4108, -81.4619, 800, 'other', '{osm}'),
    ('Kennedy Space', 'Kennedy Space Center Visitor Complex', 28.5243, -80.6819, 321, 'other', '{osm}'),
    ('Old Town', 'Old Town Kissimmee', 28.33, -81.5159, 284, 'other', '{osm}'),
    ('Pointe Orlando', 'Pointe Orlando', 28.4323, -81.4702, 251, 'other', '{osm}'),
    ('Winter Park Village', 'Winter Park Village', 28.6022, -81.3631, 269, 'other', '{osm}'),
    ('Sparkman Wharf', 'Sparkman Wharf', 27.9433, -82.4469, 150, 'other', '{osm}'),
    ('Hyde Park Village', 'Hyde Park Village', 27.9364, -82.4758, 197, 'other', '{osm}'),
    ('Armature Works', 'Armature Works', 27.9612, -82.464, 120, 'other', '{osm}'),
    ('Wynwood Walls', 'Wynwood Walls', 25.8012, -80.1997, 150, 'other', '{osm}'),
    ('CocoWalk', 'CocoWalk', 25.7286, -80.242, 120, 'other', '{osm}'),
    ('St Armands', 'St. Armands Circle', 27.3181, -82.5769, 200, 'other', '{osm}'),
    ('Daytona Boardwalk', 'Daytona Beach Boardwalk', 29.2272, -81.0069, 250, 'other', '{osm}'),
    ('Busch Gardens', 'Busch Gardens Tampa Bay', 28.0372, -82.4194, 650, 'other', '{osm}'),
    ('LEGOLAND', 'LEGOLAND Florida', 27.9886, -81.6906, 500, 'other', '{osm}')
-- Seed rows only: once a venue exists, Tower owns it (enabled, radius, name...), so re-applying
-- this file never undoes an admin's edit. Change an existing venue in Tower, not here.
on conflict (short_name) do nothing;

-- Speed traps joined the report kinds (Nov 2026). Existing databases carry the old check; swap it.
-- Only while public.traffic_reports is still the table (see "Traffic reports, masked" below).
do $$ begin
    if (select relkind from pg_class where oid = to_regclass('public.traffic_reports')) = 'r' then
        alter table public.traffic_reports drop constraint if exists traffic_reports_kind_check;
        alter table public.traffic_reports add constraint traffic_reports_kind_check
            check (kind in ('Accident', 'Hazard', 'Road Closed', 'Slow Traffic', 'Speed Trap'));
    end if;
end $$;

-- Public WZDx coverage grows through rows without shipping a new app binary.
create table if not exists public.incident_feeds (
    state text not null,
    name text not null,
    url text primary key,
    format text not null check (format in ('wzdx')),
    enabled boolean not null default true,
    terms_url text,
    updated_at timestamptz not null default now()
);
alter table public.incident_feeds enable row level security;
drop policy if exists "Anyone reads incident feeds" on public.incident_feeds;
create policy "Anyone reads incident feeds" on public.incident_feeds
    for select to anon, authenticated using (true);

insert into public.incident_feeds (state, name, url, format, enabled, terms_url) values
    ('MN', 'Minnesota DOT', 'https://mn.carsprogram.org/carsapi_v1/api/wzdx', 'wzdx', true, 'https://creativecommons.org/publicdomain/zero/1.0/'),
    ('NJ', 'New Jersey NJIT', 'https://smartworkzones.njit.edu/nj/wzdx', 'wzdx', true, 'https://creativecommons.org/publicdomain/zero/1.0/'),
    ('WA', 'Washington DOT', 'https://wzdx.wsdot.wa.gov/api/v4/WorkZoneFeed', 'wzdx', true, 'https://creativecommons.org/publicdomain/zero/1.0/'),
    ('AZ', 'Arizona Maricopa County', 'https://wzdxapi.aztech.org/construction', 'wzdx', true, 'https://creativecommons.org/publicdomain/zero/1.0'),
    ('FL', 'Florida DOT', 'https://api.depot.fdot.gov/wzdx-latest', 'wzdx', true, 'https://www.fdot.gov/agencyresources/webpoliciesandnotices.shtm')
-- Seed rows only, as for venues: a feed an admin turned off in Tower stays off when this file
-- is applied again.
on conflict (url) do nothing;

-- ---------------------------------------------------------------------------------------------
-- Posted speed limits we hold ourselves, one row per stretch of road. The app asks for the rows
-- whose box overlaps the ground it is about to drive and files them beside what OpenStreetMap
-- says. `path` is [[longitude, latitude], ...] in WGS84. Filled by the imports in
-- supabase/imports/ (Florida DOT's roadway inventory so far: state roads in all 67 counties).
create table if not exists public.speed_limit_segments (
    id bigint generated always as identity primary key,
    region text not null,
    source text not null,
    source_id text not null,
    mph smallint not null check (mph between 5 and 90),
    road text,
    county text,
    path jsonb not null,
    south double precision not null,
    west double precision not null,
    north double precision not null,
    east double precision not null,
    updated_at timestamptz not null default now(),
    unique (source, source_id)
);

create index if not exists speed_limit_segments_box on public.speed_limit_segments (south, north, west, east);

-- County and city street records are a routing estimate of the posted limit, not a survey of
-- signs, so they are marked not authoritative: the app shows them where nothing better exists,
-- and a state record or a limit someone tagged from the sign wins over them.
alter table public.speed_limit_segments add column if not exists authoritative boolean not null default true;

-- With neighbourhood streets in, a city square holds thousands of rows. This index answers
-- "which boxes overlap this one" directly; the four-column one above cannot.
create index if not exists speed_limit_segments_overlap on public.speed_limit_segments
    using gist (box(point(west, south), point(east, north)));

-- Every stored road whose box overlaps the given one, as one JSON array of
-- {"mph", "path", "authoritative"}, authoritative rows first. One value rather than rows, so
-- the API's 1,000-row page limit does not cut a city square short. Capped at 8,000.
-- Tower's RPC validates box size and applies both disabled-data filters.
do $limits$ begin
    if to_regprocedure('kova_private.check_box(double precision,double precision,double precision,double precision)') is not null then
        if coalesce((select prosecdef from pg_proc where oid =
            to_regprocedure('public.speed_limits_in_box(double precision,double precision,double precision,double precision,integer)')), false) then
            return;
        end if;
        -- Earlier iOS schemas could replace the hardened RPC with the invoker version below.
        -- Restore Tower 0027's definition if that happened.
        create or replace function public.speed_limits_in_box(p_south double precision, p_west double precision, p_north double precision, p_east double precision, p_max integer default 6000)
        returns jsonb language plpgsql stable security definer set search_path = '' as $f$
        begin
            perform kova_private.check_box(p_south, p_west, p_north, p_east);
            return (select coalesce(jsonb_agg(jsonb_build_object('mph', t.mph, 'path', t.path, 'authoritative', t.authoritative)), '[]'::jsonb)
            from (
                select s.mph, s.path, s.authoritative
                from public.speed_limit_segments s
                where box(point(s.west, s.south), point(s.east, s.north)) && box(point(p_west, p_south), point(p_east, p_north))
                  and s.region <> all (public.disabled_regions('speed_limits'))
                  and s.source <> all (public.disabled_regions('speed_limit_sources'))
                order by s.authoritative desc, s.id
                limit least(greatest(coalesce(p_max, 6000), 1), 8000)
            ) t);
        end $f$;
        revoke all on function public.speed_limits_in_box(double precision, double precision, double precision, double precision, integer)
            from public, anon, authenticated;
        grant execute on function public.speed_limits_in_box(double precision, double precision, double precision, double precision, integer)
            to anon, authenticated, service_role;
    else
        create or replace function public.speed_limits_in_box(
            p_south double precision, p_west double precision, p_north double precision, p_east double precision,
            p_max integer default 6000)
        returns jsonb
        language plpgsql stable
        set search_path = ''
        as $$
        begin
            if (p_south between -90 and 90 and p_north between p_south and 90
                and p_west between -180 and 180 and p_east between p_west and 180
                and p_north - p_south <= 1 and p_east - p_west <= 1) is not true then
                raise exception 'Invalid speed limit box' using errcode = '22023';
            end if;
            return (select coalesce(jsonb_agg(jsonb_build_object('mph', t.mph, 'path', t.path, 'authoritative', t.authoritative)), '[]'::jsonb)
            from (
                select s.mph, s.path, s.authoritative
                from public.speed_limit_segments s
                where box(point(s.west, s.south), point(s.east, s.north)) && box(point(p_west, p_south), point(p_east, p_north))
                order by s.authoritative desc, s.id
                limit least(greatest(coalesce(p_max, 6000), 1), 8000)
            ) t);
        end
        $$;

        grant execute on function public.speed_limits_in_box(double precision, double precision, double precision, double precision, integer)
            to anon, authenticated;
    end if;
end $limits$;

alter table public.speed_limit_segments enable row level security;

-- Posted limits are public record; anyone with the app may read them. Only imports write.
drop policy if exists "Anyone reads speed limits" on public.speed_limit_segments;
create policy "Anyone reads speed limits"
    on public.speed_limit_segments
    for select
    to anon, authenticated
    using (true);

-- Transit stops and rail lines outside New York (which ships inside the app from the MTA's
-- own data). Built from each agency's public GTFS schedule feed by Scripts/import_gtfs.py and
-- loaded by supabase/imports/transit.sql. The app reads the stops in the box it is looking at
-- when the Transit map is on. `routes` is the short names of the routes calling at a stop,
-- shortest first, at most twelve. `mode` is rail, metro, tram, ferry or bus; a stop takes the
-- heaviest mode that serves it. `path` is [[longitude, latitude], ...] in WGS84.
create table if not exists public.transit_stops (
    id bigint generated always as identity primary key,
    agency text not null,
    region text not null,
    agency_name text not null,
    stop_id text not null,
    name text not null,
    latitude double precision not null,
    longitude double precision not null,
    mode text not null check (mode in ('rail', 'metro', 'tram', 'ferry', 'bus')),
    routes jsonb not null default '[]'::jsonb,
    updated_at timestamptz not null default now(),
    unique (agency, stop_id)
);

create index if not exists transit_stops_box on public.transit_stops (latitude, longitude);
create index if not exists transit_stops_rail on public.transit_stops (latitude, longitude) where mode <> 'bus';

-- Rail only (trains, metros, streetcars, people movers, ferries): bus routes are not drawn.
-- A route can have up to three rows, its busiest shape first (`line_id` ends :0, :1, :2).
create table if not exists public.transit_lines (
    id bigint generated always as identity primary key,
    agency text not null,
    region text not null,
    agency_name text not null,
    line_id text not null,
    name text not null,
    long_name text,
    color text check (color is null or color ~ '^[0-9A-F]{6}$'),
    mode text not null check (mode in ('rail', 'metro', 'tram', 'ferry')),
    path jsonb not null,
    south double precision not null,
    west double precision not null,
    north double precision not null,
    east double precision not null,
    updated_at timestamptz not null default now(),
    unique (agency, line_id)
);

create index if not exists transit_lines_box on public.transit_lines (south, north, west, east);

alter table public.transit_stops enable row level security;
alter table public.transit_lines enable row level security;

-- Published timetables are public; anyone with the app may read them. Only imports write.
drop policy if exists "Anyone reads transit stops" on public.transit_stops;
create policy "Anyone reads transit stops" on public.transit_stops for select to anon, authenticated using (true);
drop policy if exists "Anyone reads transit lines" on public.transit_lines;
create policy "Anyone reads transit lines" on public.transit_lines for select to anon, authenticated using (true);

-- Where trees stand, for the 3D map (build 19). One row per zoom-14 tile that has any: a
-- 256 x 256 bitmap, row 0 at the north edge, one bit per cell, most significant bit first,
-- raw-deflated then base64. Read from ESA WorldCover (10 m) with roads, buildings and water
-- cut out; loaded by supabase/imports/tree_cover.py. The app plants the trees itself.
create table if not exists public.tree_cover_tiles (
    x integer not null,
    y integer not null,
    mask text not null,
    updated_at timestamptz not null default now(),
    primary key (x, y)
);
-- The single trees of a tile, where known (supabase/imports/tree_peaks.py, from Meta and WRI's
-- 1 m canopy height map): `trees` is a 512 x 512 bitmap, a bit set where the top of a crown is,
-- and `heights` is 64 x 64 bytes, the tallest tree in each 8 x 8 cells, in metres. Both
-- raw-deflated then base64. The app draws these in place of `mask` when a tile has them.
alter table public.tree_cover_tiles add column if not exists trees text;
alter table public.tree_cover_tiles add column if not exists heights text;
alter table public.tree_cover_tiles enable row level security;
drop policy if exists "Anyone reads tree cover" on public.tree_cover_tiles;
create policy "Anyone reads tree cover" on public.tree_cover_tiles for select using (true);
grant select on public.tree_cover_tiles to anon, authenticated;

-- ---------------------------------------------------------------------------------------------
-- Traffic reports, masked. Nobody reads another driver's id.
--
-- In production this is Tower's migration 0027_security_hardening (kova-admin repo, section 2):
-- the table moves to kova_private.traffic_reports, browser roles lose every privilege on it, and
-- public.traffic_reports becomes an owner-run, security-barrier view: signed out, no rows; signed
-- in, your own reports and other people's under two hours old with `user_id` replaced by the
-- all-zero UUID (admins see real ids); writes go through INSTEAD OF triggers that take the
-- reporter and the time from the server. The iOS, Android and web apps all read it that way.
--
-- This block records that contract here and gives a project without Tower the same masking. It
-- leaves Tower’s traffic view and trigger in place where migration 0027 already ran.
-- The app copes with all three shapes: masked ids, real ids (a project still on the plain
-- table: it only ever compares the id to the caller's own), and no `user_id` column at all.
-- ---------------------------------------------------------------------------------------------
do $mask$ begin
    if to_regclass('kova_private.traffic_reports') is not null then
        return;  -- Tower's 0027 owns it
    end if;
    create schema if not exists kova_private;
    alter table public.traffic_reports set schema kova_private;
    revoke all on kova_private.traffic_reports from public, anon, authenticated;
    grant all on kova_private.traffic_reports to service_role;
    revoke all on schema kova_private from public, anon, authenticated;
    grant usage on schema kova_private to service_role;

    execute $view$
        create view public.traffic_reports with (security_barrier = true) as
        select r.id,
               case when r.user_id = (select auth.uid()) then r.user_id
                    else '00000000-0000-0000-0000-000000000000'::uuid end as user_id,
               r.kind, r.latitude, r.longitude, r.created_at
        from kova_private.traffic_reports r
        where (select auth.uid()) is not null
          and (r.user_id = (select auth.uid())
               or (r.created_at > now() - interval '2 hours' and r.created_at <= now() + interval '5 minutes'))
    $view$;

    execute $fn$
        create or replace function public.traffic_reports_delete()
        returns trigger language plpgsql security definer set search_path = ''
        as $body$
        begin
            delete from kova_private.traffic_reports r where r.id = old.id and r.user_id = auth.uid();
            if not found then return null; end if;
            return old;
        end $body$
    $fn$;
    create trigger traffic_reports_delete instead of delete on public.traffic_reports
        for each row execute function public.traffic_reports_delete();

    revoke all on public.traffic_reports from public, anon, authenticated;
    grant select, insert, delete on public.traffic_reports to authenticated;
    grant select on public.traffic_reports to anon;  -- signed out: an empty list
    grant all on public.traffic_reports to service_role;
end $mask$;

-- Apply to both fresh and existing standalone installs. Tower owns its trigger and rate limiter.
do $standalone$ begin
    if to_regprocedure('kova_private.enforce(text,integer,interval,integer,boolean)') is not null then
        return;
    end if;
    create table if not exists kova_private.traffic_report_limits (
        user_id uuid primary key references auth.users(id) on delete cascade,
        window_start timestamptz not null,
        hits integer not null
    );
    revoke all on kova_private.traffic_report_limits from public, anon, authenticated;

    execute $fn$
        create or replace function public.traffic_reports_insert()
        returns trigger language plpgsql security definer set search_path = ''
        as $body$
        declare
            uid uuid := auth.uid();
            bucket timestamptz := date_trunc('hour', now(), 'UTC');
            allowance integer;
        begin
            if uid is null then raise exception 'Sign in to report' using errcode = '42501'; end if;
            if new.user_id is not null and new.user_id <> uid then
                raise exception 'Reports are filed as yourself' using errcode = '42501';
            end if;
            select case when coalesce(u.created_at, now()) > now() - interval '24 hours'
                        then 3 else 10 end into allowance from auth.users u where u.id = uid;
            -- One row per user. The upsert serializes concurrent writes and keeps the count
            -- even if the user withdraws their reports. A new UTC hour resets the allowance.
            insert into kova_private.traffic_report_limits as l (user_id, window_start, hits)
            values (uid, bucket, 1)
            on conflict (user_id) do update
                set window_start = excluded.window_start,
                    hits = case when l.window_start < excluded.window_start then 1 else l.hits + 1 end
                where l.window_start < excluded.window_start
                   or (l.window_start = excluded.window_start and l.hits < allowance);
            if not found then
                raise exception 'Too many requests, try again later' using errcode = 'PT429';
            end if;
            insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at)
            values (gen_random_uuid(), uid, new.kind, new.latitude, new.longitude, now())
            returning id, user_id, kind, latitude, longitude, created_at
                 into new.id, new.user_id, new.kind, new.latitude, new.longitude, new.created_at;
            return new;
        end $body$
    $fn$;
    drop trigger if exists traffic_reports_insert on public.traffic_reports;
    create trigger traffic_reports_insert instead of insert on public.traffic_reports
        for each row execute function public.traffic_reports_insert();
end $standalone$;

-- ---------------------------------------------------------------------------------------------
-- Synced places: the newest write wins in the database too, and the database issues `version`.
-- Matches kova-web supabase/after-mobile/20261205150000_sync_snapshots_newest_wins.sql, so the web, Android and iOS share one contract:
-- - 40001: an older write than the stored row, or a different one at the same time. The app
--   treats it as a conflict: pull, apply its unsent edits to the server copy, push again.
-- - 23514: a time more than 5 minutes ahead of the database clock; DETAIL `server_time=<ISO>`.
--   The app retries once stamped max(server_time, pulled row + 1 ms), then asks the person to
--   fix the phone's clock and keeps the change pending.
-- - `version`: 1 on insert, +1 on every update that changes the row (an identical rewrite keeps
--   it); whatever a client sends is ignored. iOS writes `where version = <pulled>` (and
--   `updated_at = <pulled>`) and counts a write only when the row comes back one version on
--   holding exactly its time (`SupabaseBackend.push`).
-- An earlier draft of this file (never applied to production) used a `revision` column and a
-- `sync_snapshots_bump_revision` trigger; both are removed here if a test database has them.
-- ---------------------------------------------------------------------------------------------
drop trigger if exists sync_snapshots_bump_revision on public.sync_snapshots;
drop function if exists public.sync_snapshots_bump_revision();
alter table public.sync_snapshots drop column if exists revision;

alter table public.sync_snapshots add column if not exists version bigint not null default 1;

create or replace function public.sync_snapshots_newest_wins()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    if new.updated_at is null then
        raise exception 'sync_snapshots.updated_at is required' using errcode = '23502';
    end if;
    if new.updated_at > now() + interval '5 minutes' then
        raise exception 'sync_snapshots.updated_at is in the future (check the device clock)'
            using errcode = '23514', detail = 'server_time=' || to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
    end if;
    if tg_op = 'INSERT' then
        new.version := 1;
        return new;
    end if;
    if old.updated_at is not null and new.updated_at < old.updated_at then
        raise exception 'stale snapshot: the stored copy is newer' using errcode = '40001';
    end if;
    if old.updated_at is not null and new.updated_at = old.updated_at then
        if new.favorites is distinct from old.favorites or new.recents is distinct from old.recents then
            raise exception 'stale snapshot: a different copy has the same time' using errcode = '40001';
        end if;
        new.version := old.version; -- the same write again: nothing changes
        return new;
    end if;
    new.version := old.version + 1;
    return new;
end;
$$;

-- Keep Tower's size cap. Its touch trigger would rewrite a validated timestamp, and
-- the web's earlier version-only trigger is superseded by newest-wins.
drop trigger if exists sync_snapshots_touch on public.sync_snapshots;
drop trigger if exists sync_snapshots_version on public.sync_snapshots;
drop trigger if exists sync_snapshots_newest_wins on public.sync_snapshots;
-- Rows already stamped in the future (by a fast clock before this check existed) are brought back
-- to now, or no correct device could write until then. Done with the trigger off (it would refuse
-- moving a row's time back); the whole migration runs as one transaction in the SQL editor.
update public.sync_snapshots set updated_at = now(), version = version + 1 where updated_at > now() + interval '5 minutes';
create trigger sync_snapshots_newest_wins
    before insert or update on public.sync_snapshots
    for each row execute function public.sync_snapshots_newest_wins();

-- ---------------------------------------------------------------------------------------------
-- Checks, as the browser roles would see it. Any failure aborts the whole transaction above.
-- ---------------------------------------------------------------------------------------------
do $verify$
declare
    role_name text;
begin
    if (select relkind from pg_class where oid = to_regclass('public.traffic_reports')) is distinct from 'v' then
        raise exception 'check failed: public.traffic_reports must be the masking view';
    end if;
    if not coalesce((select 'security_barrier=true' = any (reloptions) from pg_class where oid = 'public.traffic_reports'::regclass), false) then
        raise exception 'check failed: the traffic_reports view must be a security barrier';
    end if;
    if position('00000000-0000-0000-0000-000000000000' in pg_get_viewdef('public.traffic_reports'::regclass)) = 0 then
        raise exception 'check failed: the traffic_reports view must mask other reporters';
    end if;
    foreach role_name in array array['anon', 'authenticated'] loop
        if has_schema_privilege(role_name, 'kova_private', 'usage') then
            raise exception 'check failed: % can reach schema kova_private', role_name;
        end if;
        if has_table_privilege(role_name, 'kova_private.traffic_reports', 'select,insert,update,delete')
           or has_table_privilege(role_name, 'public.pending_apple_revocations', 'select,insert,update,delete')
           or has_table_privilege(role_name, 'public.pending_screenshot_deletions', 'select,insert,update,delete') then
            raise exception 'check failed: % can touch a kova_private table', role_name;
        end if;
    end loop;
    foreach role_name in array array['anon', 'authenticated'] loop
        if has_function_privilege(role_name, 'public.delete_account_queuing_revocation(uuid, uuid, text, text, text)', 'execute')
           or has_function_privilege(role_name, 'public.authorize_account_deletion(uuid, uuid, text)', 'execute') then
            raise exception 'check failed: % can run delete_account_queuing_revocation', role_name;
        end if;
        if has_function_privilege(role_name, 'kova_private.forget_account_feedback(uuid)', 'execute') then
            raise exception 'check failed: % can run forget_account_feedback', role_name;
        end if;
        if has_function_privilege(role_name, 'public.queue_orphan_screenshots(integer)', 'execute') then
            raise exception 'check failed: % can run queue_orphan_screenshots', role_name;
        end if;
    end loop;
    if not exists (select 1 from pg_trigger where tgrelid = 'public.sync_snapshots'::regclass and tgname = 'sync_snapshots_newest_wins')
       or not exists (select 1 from pg_attribute where attrelid = 'public.sync_snapshots'::regclass and attname = 'version' and not attisdropped) then
        raise exception 'check failed: sync_snapshots is missing its version column or newest-wins trigger';
    end if;
end $verify$;

commit;
