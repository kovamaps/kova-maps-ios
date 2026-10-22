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
--      (Client ID = your app's bundle ID, com.danielguzman.waypoint; Supabase's native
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
    kind text not null,
    latitude double precision not null,
    longitude double precision not null,
    created_at timestamptz not null default now()
);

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
-- Account deletion (App Store Review Guideline 5.1.1(v)).
--
-- Any app that lets people create an account has to let them delete it from inside the app.
-- The app only holds the public anon key, which can't touch auth.users, so the deleting is done
-- here: a function that runs with the owner's rights but can only ever delete the caller.
-- Deleting the auth.users row cascades to sync_snapshots and traffic_reports (both reference it
-- with `on delete cascade`), so nothing tied to the account is left behind.
-- ---------------------------------------------------------------------------

create or replace function public.delete_my_account()
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
    if auth.uid() is null then
        raise exception 'not signed in';
    end if;
    delete from auth.users where id = auth.uid();
end;
$$;

-- Signed-in users only; nobody else can call it at all.
revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;

-- ---------------------------------------------------------------------------
-- Moderating traffic reports (App Store Review Guideline 1.2: apps with content from other users
-- need a way to flag it, a way to block abusive users, and someone acting on both).
--
-- Flagging: any signed-in driver can flag someone else's report once. Two flags from different
-- drivers delete it straight away, so a fake closure can't sit on everyone's map for two hours.
-- Blocking: drivers can hide one person's reports in the app (stored on the device). To stop an
-- account filing at all, add it to blocked_reporters by hand in the dashboard:
--   insert into public.blocked_reporters (user_id, reason) values ('<uuid>', 'fake closures');
-- To see who's being flagged most:
--   select r.user_id, count(*) from public.traffic_report_flags f
--   join public.traffic_reports r on r.id = f.report_id group by 1 order by 2 desc;
-- (Flags go with their report when it's deleted, so check this regularly.)
-- ---------------------------------------------------------------------------

create table if not exists public.traffic_report_flags (
    report_id uuid not null references public.traffic_reports (id) on delete cascade,
    flagged_by uuid not null references auth.users (id) on delete cascade,
    created_at timestamptz not null default now(),
    primary key (report_id, flagged_by)
);

alter table public.traffic_report_flags enable row level security;

-- Flag as yourself, and never your own report.
create policy "Users flag others' reports"
    on public.traffic_report_flags
    for insert
    to authenticated
    with check (
        auth.uid() = flagged_by
        and not exists (
            select 1 from public.traffic_reports r where r.id = report_id and r.user_id = auth.uid()
        )
    );

create or replace function public.remove_heavily_flagged_report()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    if (select count(*) from public.traffic_report_flags where report_id = new.report_id) >= 2 then
        delete from public.traffic_reports where id = new.report_id;
    end if;
    return new;
end;
$$;

drop trigger if exists remove_heavily_flagged_report on public.traffic_report_flags;
create trigger remove_heavily_flagged_report
    after insert on public.traffic_report_flags
    for each row execute function public.remove_heavily_flagged_report();

create table if not exists public.blocked_reporters (
    user_id uuid primary key references auth.users (id) on delete cascade,
    reason text,
    created_at timestamptz not null default now()
);

-- RLS on with no policies: nobody but the dashboard (service role) can read or change it.
alter table public.blocked_reporters enable row level security;

-- The policy below runs as the user, who can't read blocked_reporters, so the lookup goes
-- through a function that can — and only ever answers about the caller.
create or replace function public.is_blocked_reporter()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (select 1 from public.blocked_reporters where user_id = auth.uid());
$$;

-- Replaces the insert policy above: blocked accounts can no longer file.
drop policy if exists "Users file their own reports" on public.traffic_reports;
create policy "Users file their own reports"
    on public.traffic_reports
    for insert
    to authenticated
    with check (
        auth.uid() = user_id
        and not public.is_blocked_reporter()
    );
