-- Ends a camera import session (camera_import_session.sql): run as postgres afterwards, also
-- after a failed import or a second time. It ends with two counts, both 0, and fails otherwise.
\set ON_ERROR_STOP 1
-- The role's oid, to find its connections after the drop (a dropped role's backend has no name).
select coalesce((select oid from pg_roles where rolname = 'kova_camera_importer'), 0) as importer_oid \gset
-- 1. No new login (committed on its own, so it holds while the open connections are ended).
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'kova_camera_importer') then
    alter role kova_camera_importer nologin;
  end if;
end $$;
-- 2. End the open connections; none can come back. (On Supabase this needs pg_signal_backend; see
-- camera_import_session.sql.) Termination is asynchronous, and a login that began just before
-- NOLOGIN may appear late: end whatever is there, again each 0.1 s, until none has been seen for
-- a whole second, for up to 10 s.
do $$ declare waited int := 0; quiet int := 0; begin
  loop
    perform pg_stat_clear_snapshot();     -- pg_stat_activity is otherwise read once per transaction
    if exists (select 1 from pg_stat_activity where usename = 'kova_camera_importer') then
      quiet := 0;
      perform pg_terminate_backend(pid) from pg_stat_activity where usename = 'kova_camera_importer';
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
-- 3. Drop everything in one transaction: both go, or neither.
begin;
drop schema if exists kova_import cascade;
drop role if exists kova_camera_importer;
commit;
-- 4. Anything of the role that still appeared (it can do nothing: its functions and grants are
-- gone) is ended too, and the script fails, to be run again.
select count(*) = 0 as none_left from pg_stat_activity where usesysid = :importer_oid \gset
select pg_terminate_backend(pid) from pg_stat_activity where usesysid = :importer_oid;
\if :none_left
\else
  select 'an importer connection appeared after the drop; it was ended: run this again'::int;
\endif
select count(*) from pg_roles where rolname = 'kova_camera_importer'
union all select count(*) from pg_namespace where nspname = 'kova_import';
select not exists (select 1 from pg_roles where rolname = 'kova_camera_importer')
   and not exists (select 1 from pg_namespace where nspname = 'kova_import') as clean \gset
\if :clean
\else
  select 'the importer role or kova_import schema is still there'::int;   -- fails, so psql exits 3
\endif
