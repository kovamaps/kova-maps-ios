-- Ends a camera import session (camera_import_session.sql): run as postgres afterwards, also
-- after a failed import or a second time. It prints two counts, both 0, and fails otherwise.
\set ON_ERROR_STOP 1
-- 1. No new login (committed on its own, so it holds while the open connections are ended).
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'kova_camera_importer') then
    alter role kova_camera_importer nologin;
  end if;
end $$;
-- 2. End the open connections; none can come back.
select pg_terminate_backend(pid) from pg_stat_activity where usename = 'kova_camera_importer';
-- 3. Drop everything in one transaction: both go, or neither.
begin;
drop schema if exists kova_import cascade;
drop role if exists kova_camera_importer;
commit;
select count(*) from pg_roles where rolname = 'kova_camera_importer'
union all select count(*) from pg_namespace where nspname = 'kova_import';
select not exists (select 1 from pg_roles where rolname = 'kova_camera_importer')
   and not exists (select 1 from pg_namespace where nspname = 'kova_import') as clean \gset
\if :clean
\else
  select 'the importer role or kova_import schema is still there'::int;   -- fails, so psql exits 3
\endif
