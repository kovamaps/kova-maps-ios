-- Android standalone development schema. For a shared deployment, follow
-- android/docs/security-hardening.md and use the canonical migrations there.
begin;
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
drop policy if exists "Signed-in users read all reports" on public.traffic_reports;
create policy "Signed-in users read all reports"
    on public.traffic_reports
    for select
    to authenticated
    using (true);

-- But you can only file one as yourself, and only delete your own.
drop policy if exists "Users file their own reports" on public.traffic_reports;
create policy "Users file their own reports"
    on public.traffic_reports
    for insert
    to authenticated
    with check (auth.uid() = user_id);

drop policy if exists "Users delete their own reports" on public.traffic_reports;
create policy "Users delete their own reports"
    on public.traffic_reports
    for delete
    to authenticated
    using (auth.uid() = user_id);

-- The canonical shared schema masks reporter IDs through a security-barrier view.
-- This standalone table exposes only the map columns through column grants. RLS
-- still uses the reporter ID internally to check inserts and deletes.
revoke all on public.traffic_reports from public, anon, authenticated;
revoke select (user_id) on public.traffic_reports from public, anon, authenticated;
grant select (id, kind, latitude, longitude, created_at)
    on public.traffic_reports to anon, authenticated;
grant insert (user_id, kind, latitude, longitude, created_at)
    on public.traffic_reports to authenticated;
grant delete on public.traffic_reports to authenticated;

-- Reports go stale fast and the app already ignores anything older than two hours. Sweeping them
-- server-side keeps the table from growing forever; run it on a schedule (Database -> Cron) or by
-- hand.
--   delete from public.traffic_reports where created_at < now() - interval '1 day';


-- The shared version and clock contract, from kova-web's
-- 20261205140000_sync_snapshots_version.sql and
-- after-mobile/20261205150000_sync_snapshots_newest_wins.sql. This standalone
-- schema installs the final trigger for testing current clients together.
alter table public.sync_snapshots add column if not exists version bigint not null default 1;
drop trigger if exists sync_snapshots_version on public.sync_snapshots;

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

drop trigger if exists sync_snapshots_newest_wins on public.sync_snapshots;
-- Rows already stamped in the future (by a fast clock before this check existed) are brought back
-- to now, or no correct device could write until then. Done with the trigger off (it would refuse
-- moving a row's time back); the whole migration runs as one transaction in the SQL editor.
-- The version moves too, so a device holding the old (version, time) pair sees the change.
update public.sync_snapshots set updated_at = now(), version = version + 1 where updated_at > now() + interval '5 minutes';
create trigger sync_snapshots_newest_wins
    before insert or update on public.sync_snapshots
    for each row execute function public.sync_snapshots_newest_wins();

commit;
