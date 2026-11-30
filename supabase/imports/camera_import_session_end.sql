-- Ends a camera import session (camera_import_session.sql): run as postgres afterwards, also
-- after a failed import or a second time. It ends with two counts, both 0, and fails otherwise.
-- Run it over a direct connection (it keeps a session setting across statements), with the
-- session's token_sha256 set:
--   { printf "\\set token_sha256 '%s'\n" "$SHA"; cat camera_import_session_end.sql; } | psql -X
--
-- Setup and the drop below take public.enforcement_cameras in SHARE UPDATE EXCLUSIVE mode, so they
-- never interleave. The importer has no privilege on the table, but a publish it runs (security
-- definer) holds SHARE ROW EXCLUSIVE, which conflicts: so the session is expired, its connections
-- ended and its login disabled before that lock is waited for.
\set ON_ERROR_STOP 1
-- Which session to end: its token_sha256, as given to camera_import_session.sql. A run for another
-- session (one an operator opened since) refuses instead of ending it.
\if :{?token_sha256}
\else
  \echo 'set token_sha256 to the sha256 of the session to end'
  select 'set token_sha256 first'::int;   -- fails, so psql exits 3
\endif
select set_config('kova.end_token_sha256', :'token_sha256', false) is null as unset \gset kova_
-- A wait for the lock below fails after 30 s instead of hanging (behind a pooler, say).
set lock_timeout = '30s';
-- The role this run ends, found before anything else: a session created after this point (by
-- another operator) is refused below, not ended.
select coalesce((select oid from pg_roles where rolname = 'kova_camera_importer'), 0) as importer_oid \gset
select set_config('kova.importer_oid', :'importer_oid', false) is null as unset \gset kova_

-- Scope: one database. drop owned cleans only the one this runs in; step 3 refuses if the
-- importer has anything in another database.
-- 1. The session ends now, before anything is waited for: check_token and the commit check refuse
-- from here on, whatever happens below (an update of kova_import.session, which the importer
-- cannot write or lock). Only the session named by token_sha256, under the role found above, is
-- ended. Committed on its own.
do $$ begin
  if coalesce((select oid from pg_roles where rolname = 'kova_camera_importer'), 0)
     <> current_setting('kova.importer_oid')::oid then
    raise exception 'the importer role changed while this ran (a new session?); nothing ended';
  end if;
  if to_regclass('kova_import.session') is not null then     -- nested: planned only if it exists
    if not exists (select 1 from kova_import.session where token_sha256 = current_setting('kova.end_token_sha256')) then
      raise exception 'the open session is not the one named by token_sha256; nothing ended';
    end if;
    update kova_import.session set valid_until = least(valid_until, clock_timestamp());
  end if;
end $$;

-- 2. End the open connections (a publish among them gives up its locks). A publish whose commit
-- check passed just before step 1 may still have committed then: it passed every check while the
-- session was open; from step 1 on, none can.
-- Needs pg_signal_backend on Supabase; see camera_import_session.sql. Termination is
-- asynchronous: end whatever is there, again each 0.1 s, until none has been seen for a whole
-- second, for up to 10 s; a client that keeps reconnecting does not stop the script here: 2b
-- disables the login whatever this loop saw, and the loop after it is the one that fails.
do $$ declare waited int := 0; quiet int := 0; importer oid := current_setting('kova.importer_oid')::oid; begin
  loop
    perform pg_stat_clear_snapshot();     -- pg_stat_activity is otherwise read once per transaction
    if exists (select 1 from pg_stat_activity where usesysid = importer) then
      quiet := 0;
      perform pg_terminate_backend(pid) from pg_stat_activity where usesysid = importer;
    else
      quiet := quiet + 1;
    end if;
    exit when quiet >= 10;
    if waited >= 100 then        -- a client reconnecting: go on to NOLOGIN (2b), which ends that
      raise notice 'importer connections still appearing after 10 s; disabling the login next';
      exit;
    end if;
    perform pg_sleep(0.1);
    waited := waited + 1;
  end loop;
end $$;

-- 2b. No new login. After step 2, since the importer could hold its own role row (an open
-- ALTER ROLE ... PASSWORD) and make this wait; its connections are gone now. Then end anything
-- that logged in meanwhile.
-- Each try waits at most 1 s for the role row; if a new connection holds it, that connection is
-- ended and the pair tried again, up to 10 times.
do $$ declare tries int := 0; importer oid := current_setting('kova.importer_oid')::oid; begin
  perform set_config('lock_timeout', '1s', true);
  loop
    begin
      if importer <> 0 and exists (select 1 from pg_roles where rolname = 'kova_camera_importer') then
        alter role kova_camera_importer nologin;
        -- The ALTER holds the role row now: if the name no longer has the captured oid (dropped and
        -- made again since), undo it (this block's subtransaction) and leave that role alone.
        if (select oid from pg_roles where rolname = 'kova_camera_importer') <> importer then
          raise exception using errcode = 'KV001', message = 'another importer role';
        end if;
      end if;
      exit;
    exception
      when sqlstate 'KV001' then
        raise notice 'the importer role was replaced since this run began; NOLOGIN not applied to it';
        exit;
      when internal_error then
        -- An ALTER ROLE (a password change) that committed while this waited: Postgres reports
        -- "tuple concurrently updated". The row is free again; take it as a retry.
        if sqlerrm not like '%concurrently updated%' then
          raise;
        end if;
        tries := tries + 1;
        raise notice 'NOLOGIN met a concurrent update of the role row (try %); trying again', tries;
        if tries >= 10 then
          raise exception 'could not set the importer role NOLOGIN: its row kept changing';
        end if;
        perform pg_stat_clear_snapshot();
        perform pg_terminate_backend(pid) from pg_stat_activity where usesysid = importer;
        perform pg_sleep(0.2);
      when lock_not_available then
        tries := tries + 1;
        raise notice 'NOLOGIN waited on the role row (try %); ending its holders', tries;
        if tries >= 10 then
          raise exception 'could not set the importer role NOLOGIN: its row stayed locked';
        end if;
        perform pg_stat_clear_snapshot();   -- see a holder that connected since the last read
        perform pg_terminate_backend(pid) from pg_stat_activity where usesysid = importer;
        perform pg_sleep(0.2);
    end;
  end loop;
end $$;
do $$ declare waited int := 0; quiet int := 0; importer oid := current_setting('kova.importer_oid')::oid; begin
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

-- 3. Drop the schema and the role in one transaction, under the setup's lock (so no setup runs
-- inside it): both go, or neither; and only if the role is still the one found above.
begin;
lock table public.enforcement_cameras in share update exclusive mode;
do $$ begin
  if coalesce((select oid from pg_roles where rolname = 'kova_camera_importer'), 0)
     <> current_setting('kova.importer_oid')::oid then
    raise exception 'the importer role changed while this ran (a new session?); nothing dropped';
  end if;
  -- drop owned reaches only this database; an object the login owns in another one would make the
  -- role undroppable, so it is named here instead of a bare dependency error. Shared objects
  -- (dbid 0: a database or tablespace it owns or has privileges on) are named below too.
  if exists (select 1 from pg_shdepend d where d.refclassid = 'pg_authid'::regclass
             and d.refobjid = current_setting('kova.importer_oid')::oid
             and d.dbid not in (0, (select oid from pg_database where datname = current_database()))) then
    raise exception 'the importer owns or holds privileges on objects in database(s) %; drop them there first',
      (select string_agg(distinct db.datname, ', ') from pg_shdepend d join pg_database db on db.oid = d.dbid
       where d.refclassid = 'pg_authid'::regclass and d.refobjid = current_setting('kova.importer_oid')::oid
         and d.dbid <> (select oid from pg_database where datname = current_database()));
  end if;
  if exists (select 1 from pg_shdepend d where d.refclassid = 'pg_authid'::regclass
             and d.refobjid = current_setting('kova.importer_oid')::oid and d.dbid = 0) then
    raise exception 'the importer owns or holds privileges on shared objects (%); drop or reassign them first',
      (select string_agg(case d.classid when 'pg_database'::regclass then 'database ' || (select datname from pg_database where oid = d.objid)
                                        when 'pg_tablespace'::regclass then 'tablespace ' || (select spcname from pg_tablespace where oid = d.objid)
                                        else d.classid::regclass::text end, ', ')
       from pg_shdepend d where d.refclassid = 'pg_authid'::regclass
         and d.refobjid = current_setting('kova.importer_oid')::oid and d.dbid = 0);
  end if;
end $$;
drop schema if exists kova_import cascade;
do $$ begin      -- anything else the login made (a large object, a table where PUBLIC may create)
  if exists (select 1 from pg_roles where rolname = 'kova_camera_importer') then
    -- On Supabase postgres is not a superuser (CREATEROLE only, createrole_self_grant unset), so
    -- it holds no privileges of the role it created; drop owned needs them. It has ADMIN OPTION on
    -- that role, so it grants itself membership first (gone with the role, in this transaction).
    if not pg_has_role(current_user, 'kova_camera_importer', 'usage') then
      begin
        -- GRANT ... WITH INHERIT needs PostgreSQL 16 or later (production runs 17.6).
        execute format('grant kova_camera_importer to %I with inherit true', current_user);
      exception when insufficient_privilege or invalid_grant_operation then
        raise exception 'the admin % cannot grant itself kova_camera_importer (no ADMIN OPTION on it): '
          'run the end as the role that ran camera_import_session.sql, or as a superuser', current_user;
      end;
    end if;
    execute 'drop owned by kova_camera_importer';
  end if;
end $$;
drop role if exists kova_camera_importer;
commit;

-- 4. A connection of the role that still appeared (it can do nothing: its functions and grants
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
