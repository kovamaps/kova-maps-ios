-- Ends a camera import session (camera_import_session.sql): run as postgres afterwards, also
-- after a failed import or a second time. It ends with two counts, both 0, and fails otherwise.
\set ON_ERROR_STOP 1
-- The setup's lock, held by this connection to the end (session level), so another end run or a
-- new setup cannot interleave with any step below.
do $$ begin perform pg_advisory_lock(hashtext('kova_import_session')); end $$;
-- The role's oid, to find its connections after the drop (a dropped role's backend has no name).
select coalesce((select oid from pg_roles where rolname = 'kova_camera_importer'), 0) as importer_oid \gset
-- Kept as a setting too, for the blocks below (psql does not substitute inside $$).
select set_config('kova.importer_oid', :'importer_oid', false) is null as unset \gset kova_
-- 0. The session ends now: check_token and the commit check refuse from here on, whatever happens
-- to the steps below (an open connection cannot go on publishing if they fail).
do $$ begin
  if to_regclass('kova_import.session') is not null   -- the session this run found, not a newer one
     and (select oid from pg_roles where rolname = 'kova_camera_importer') = current_setting('kova.importer_oid')::oid then
    update kova_import.session set valid_until = least(valid_until, clock_timestamp());
  end if;
end $$;
-- 1. No new login (committed on its own, so it holds while the open connections are ended).
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'kova_camera_importer'
             and oid = current_setting('kova.importer_oid')::oid) then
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
    if exists (select 1 from pg_stat_activity where usesysid = current_setting('kova.importer_oid')::oid) then
      quiet := 0;
      perform pg_terminate_backend(pid) from pg_stat_activity
      where usesysid = current_setting('kova.importer_oid')::oid;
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
-- 3. Drop everything in one transaction: both go, or neither; and only if the role is still the
-- one this run found (a session started meanwhile by another operator is not ended here).
begin;
-- The setup's lock: a session cannot be created between this check and the drops.
do $$ begin perform pg_advisory_xact_lock(hashtext('kova_import_session')); end $$;
do $$ begin
  if coalesce((select oid from pg_roles where rolname = 'kova_camera_importer'), 0)
     <> current_setting('kova.importer_oid')::oid then
    raise exception 'the importer role changed while this ran (a new session?); nothing dropped';
  end if;
end $$;
drop schema if exists kova_import cascade;
drop role if exists kova_camera_importer;
commit;
-- 4. A connection of the role that still appeared (it can do nothing: its functions and grants
-- are gone) is found by the oid captured at the start, ended, and waited for; the script fails if
-- any is still there after 10 s.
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
