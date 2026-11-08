-- Run this once in your Supabase project's SQL editor (Project -> SQL Editor -> New query).
-- Backs Waypoint's account sync: one row per signed-in user, holding their whole Favorites +
-- Recents snapshot as JSON. See Waypoint/Services/SupabaseBackend.swift and SyncCoordinator.swift.

create table if not exists public.sync_snapshots (
    user_id uuid primary key references auth.users (id) on delete cascade,
    favorites jsonb not null default '[]'::jsonb,
    recents jsonb not null default '[]'::jsonb,
    updated_at timestamptz not null default now()
);

alter table public.sync_snapshots enable row level security;

-- Each user can only ever read or write their own row — enforced in Postgres, not just in the app.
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
    kind text not null check (kind in ('Accident', 'Hazard', 'Road Closed', 'Slow Traffic')),
    latitude double precision not null check (latitude between -90 and 90),
    longitude double precision not null check (longitude between -180 and 180),
    created_at timestamptz not null default now()
);

-- A table created before those checks were added keeps its old shape, because "if not exists"
-- skips it. Add them here; run once, the guard makes it safe to run again. Any existing row that
-- breaks one needs deleting first.
do $$
begin
    if not exists (select 1 from pg_constraint where conname = 'traffic_reports_kind_check') then
        alter table public.traffic_reports add constraint traffic_reports_kind_check
            check (kind in ('Accident', 'Hazard', 'Road Closed', 'Slow Traffic'));
    end if;
    if not exists (select 1 from pg_constraint where conname = 'traffic_reports_latitude_check') then
        alter table public.traffic_reports add constraint traffic_reports_latitude_check
            check (latitude between -90 and 90);
    end if;
    if not exists (select 1 from pg_constraint where conname = 'traffic_reports_longitude_check') then
        alter table public.traffic_reports add constraint traffic_reports_longitude_check
            check (longitude between -180 and 180);
    end if;
end $$;

-- The app asks for a bounding box of recent reports, so that's what gets indexed.
create index if not exists traffic_reports_area_idx
    on public.traffic_reports (created_at desc, latitude, longitude);

alter table public.traffic_reports enable row level security;

-- Anyone signed in can see everyone's reports — that's the entire point of the layer.
create policy "Signed-in users read all reports"
    on public.traffic_reports
    for select
    to authenticated
    using (true);

-- But you can only file one as yourself, and only delete your own.
create policy "Users file their own reports"
    on public.traffic_reports
    for insert
    to authenticated
    with check (auth.uid() = user_id);

create policy "Users delete their own reports"
    on public.traffic_reports
    for delete
    to authenticated
    using (auth.uid() = user_id);

-- Reports go stale fast and the app already ignores anything older than two hours. Sweeping them
-- server-side keeps the table from growing forever; run it on a schedule (Database -> Cron) or by
-- hand.
--   delete from public.traffic_reports where created_at < now() - interval '1 day';

-- ---------------------------------------------------------------------------
-- Feedback: the Profile sheet's "Send Feedback" form (and shake-to-report).
-- See Waypoint/Services/FeedbackService.swift and SupabaseBackend.sendFeedback.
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
drop policy if exists "Anyone can send feedback" on public.feedback;
create policy "Anyone can send feedback"
    on public.feedback
    for insert
    to anon, authenticated
    with check (user_id is null or user_id = auth.uid());

-- The app inserts with Prefer: return=minimal, so it never needs SELECT. Belt and braces:
revoke select, update, delete on public.feedback from anon, authenticated;

-- Screenshots: a private Storage bucket, insert-only from the app.
--   Either create it in the dashboard (Storage -> New bucket -> name "feedback-screenshots",
--   Public OFF, file size limit 5 MB, allowed MIME types image/jpeg) or run:
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('feedback-screenshots', 'feedback-screenshots', false, 5242880, array['image/jpeg'])
on conflict (id) do nothing;

-- Upload only, no reading, overwriting (upsert needs UPDATE) or deleting back.
drop policy if exists "Anyone can upload feedback screenshots" on storage.objects;
create policy "Anyone can upload feedback screenshots"
    on storage.objects
    for insert
    to anon, authenticated
    with check (bucket_id = 'feedback-screenshots');

-- Clean up old screenshots on a schedule if you like; rows keep the path, so delete both:
--   delete from public.feedback where created_at < now() - interval '1 year';


-- ---------------------------------------------------------------------------
-- Account deletion: "Delete Account" in the Profile sheet (App Review guideline 5.1.1(v)).
--
-- Runs as the function owner so it may delete from auth.users, which the anon/authenticated
-- roles cannot touch directly. It only ever deletes the caller: auth.uid() is the session's
-- user and nothing else is accepted. The foreign keys above remove the user's sync snapshot
-- and traffic reports (cascade) and detach their feedback (set null).
-- ---------------------------------------------------------------------------

create or replace function public.delete_my_account()
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
    if auth.uid() is null then
        raise exception 'not signed in';
    end if;
    delete from auth.users where id = auth.uid();
end;
$$;

revoke all on function public.delete_my_account() from public;
grant execute on function public.delete_my_account() to authenticated;
