-- Ends a camera import session (camera_import_session.sql): run as postgres afterwards, also
-- after a failed import or a second time. It ends with two counts, both 0, and fails otherwise.
-- Run it over a direct connection (it keeps a session setting across statements).
--
-- Setup and both steps below take public.enforcement_cameras in SHARE UPDATE EXCLUSIVE mode, so
-- they never interleave. The importer login cannot take that lock (it has no privilege on the
-- table), so it cannot hold teardown off; normal reads and writes of the table are not blocked.
\set ON_ERROR_STOP 1
-- The role this run ends, found before anything else: a session created after this point (by
-- another operator) is refused below, not ended.
select coalesce((select oid from pg_roles where rolname = 'kova_camera_importer'), 0) as importer_oid \gset
select set_config('kova.importer_oid', :'importer_oid', false) is null as unset \gset kova_

-- 1. The session ends now, and no new login: check_token and the commit check refuse from here
-- on (every entry point runs at READ COMMITTED, so each sees this at once), whatever happens to
-- step 2. Committed on its own.
begin;
lock table public.enforcement_cameras in share update exclusive mode;
do $$ begin
  if coalesce((select oid from pg_roles where rolname = 'kova_camera_importer'), 0)
     <> current_setting('kova.importer_oid')::oid then
    raise exception 'the importer role changed while this ran (a new session?); nothing ended';
  end if;
  if to_regclass('kova_import.session') is not null then
    update kova_import.session set valid_until = least(valid_until, clock_timestamp());
  end if;
  if current_setting('kova.importer_oid')::oid <> 0 then
    alter role kova_camera_importer nologin;
  end if;
end $$;
commit;

-- 2. End the open connections, then drop the schema and the role, in one transaction: both go,
-- or neither. (Ending connections needs pg_signal_backend on Supabase; see
-- camera_import_session.sql.) Termination is asynchronous: wait up to 10 s, until none has been
-- seen for a whole second.
begin;
lock table public.enforcement_cameras in share update exclusive mode;
do $$ declare waited int := 0; quiet int := 0; importer oid := current_setting('kova.importer_oid')::oid; begin
  if coalesce((select oid from pg_roles where rolname = 'kova_camera_importer'), 0) <> importer then
    raise exception 'the importer role changed while this ran (a new session?); nothing dropped';
  end if;
  loop
    perform pg_stat_clear_snapshot();     -- pg_stat_activity is otherwise read once per transaction
    if exists (select 1 from pg_stat_activity where usesysid = importer) then
      quiet := 0;
      perform pg_terminate_backend(pid) from pg_stat_activity where usesysid = importer;
    else
      quiet := quiet + 1;
    end if;
    exit when quiet >= 10;
    if waited >= 100 then
      raise exception 'importer connections still open 10 s after they were ended';
    end if;
    perform pg_sleep(0.1);
    waited := waited + 1;
  end loop;
end $$;
drop schema if exists kova_import cascade;
drop role if exists kova_camera_importer;
commit;

-- 3. A connection of the role that still appeared (it can do nothing: its functions and grants
-- are gone) is found by the captured oid, ended, and waited for; fails if any is left after 10 s.
do $$ declare waited int := 0; importer oid := current_setting('kova.importer_oid')::oid; begin
  if importer = 0 then return; end if;
  loop
    perform pg_stat_clear_snapshot();
    exit when not exists (select 1 from pg_stat_activity where usesysid = importer);
    if waited >= 100 then
      raise exception 'a connection of the dropped importer role is still open 10 s after it was ended';
    end if;
    perform pg_terminate_backend(pid) from pg_stat_activity where usesysid = importer;
    perform pg_sleep(0.1);
    waited := waited + 1;
  end loop;
end $$;
select count(*) from pg_roles where rolname = 'kova_camera_importer'
union all select count(*) from pg_namespace where nspname = 'kova_import';
select not exists (select 1 from pg_roles where rolname = 'kova_camera_importer')
   and not exists (select 1 from pg_namespace where nspname = 'kova_import') as clean \gset
\if :clean
\else
  select 'the importer role or kova_import schema is still there'::int;   -- fails, so psql exits 3
\endif
