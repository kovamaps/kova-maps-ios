-- Ends a camera import session (camera_import_session.sql): run as postgres afterwards, also
-- after a failed import. Both counts at the end must be 0.
\set ON_ERROR_STOP 1
-- No new login first (committed on its own, so it holds while the open ones are ended), then
-- end the open ones, then drop: no window in which the importer can connect again.
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'kova_camera_importer') then
    alter role kova_camera_importer nologin;
  end if;
end $$;
select pg_terminate_backend(pid) from pg_stat_activity where usename = 'kova_camera_importer';
drop schema if exists kova_import cascade;
drop role if exists kova_camera_importer;
select count(*) from pg_roles where rolname = 'kova_camera_importer'
union all select count(*) from pg_namespace where nspname = 'kova_import';
