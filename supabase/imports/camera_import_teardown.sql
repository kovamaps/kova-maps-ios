-- Closes a camera import session (camera_import_session.sql). Run as postgres; safe to run twice.
\set ON_ERROR_STOP on
drop schema if exists kova_import cascade;
drop role if exists kova_camera_importer;
select (select count(*) from pg_roles where rolname = 'kova_camera_importer')
     + (select count(*) from pg_namespace where nspname = 'kova_import') as left_over;  -- 0
