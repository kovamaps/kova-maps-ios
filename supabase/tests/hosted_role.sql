-- Hosted Supabase runs migrations as `postgres`, which is NOT a superuser there, while these tests run as a
-- local superuser. A function declared with `set <parameter> = ...` that only a superuser may put on a function
-- (such as `set request.jwt.claims = ''`: an unregistered, dotted parameter) therefore applied locally and
-- failed on hosted Supabase with 42501 "permission denied to set parameter", aborting the whole migration.
-- This file re-declares every SET clause found on a function in the database as a non-superuser role, so that
-- class of failure stops the tests locally. A known-bad canary proves the probe catches it.
-- Run by supabase/tests/schema_compatibility.sh (iOS alone, and over Tower 0027). Everything is rolled back.
-- The same probe as Tower's supabase/tests/hosted_role_test.sql.
\set ON_ERROR_STOP 1
begin;
create role kova_hosted_postgres nosuperuser nologin;
create schema kova_hosted_probe authorization kova_hosted_postgres;
-- The canary: what 0027 and the iOS schema used to declare.
create function kova_hosted_probe.canary() returns void language sql
set request.jwt.claims = '' as $$ select $$;

create function kova_hosted_probe.refused() returns table (fn text, setting text, err text)
language plpgsql as $$
declare
    r record;
    parts text[];
begin
    for r in
        select p.oid::regprocedure::text as fn, c.setting
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
          cross join lateral unnest(p.proconfig) as c(setting)
         where n.nspname not in ('pg_catalog', 'information_schema')
           and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
         order by 1, 2
    loop
        parts := regexp_match(r.setting, '^([^=]+)=(.*)$');
        begin
            set local role kova_hosted_postgres;
            execute format('create or replace function kova_hosted_probe.probe() returns void language sql set %s = %L as $p$ select $p$',
                           (select string_agg(quote_ident(x), '.') from unnest(string_to_array(parts[1], '.')) x), parts[2]);
            reset role;
        exception when others then
            reset role;
            fn := r.fn; setting := r.setting; err := sqlstate || ' ' || sqlerrm;
            return next;
        end;
    end loop;
end $$;

do $$
declare
    bad record;
    n integer := 0;
begin
    if not exists (select 1 from kova_hosted_probe.refused() where fn = 'kova_hosted_probe.canary()' and err like '42501 %') then
        raise exception 'FAIL: the non-superuser probe did not catch the canary (set request.jwt.claims on a function)';
    end if;
    for bad in select * from kova_hosted_probe.refused() where fn <> 'kova_hosted_probe.canary()' loop
        raise warning 'FAIL: % has "set %", which a non-superuser (hosted Supabase''s postgres) cannot declare: %', bad.fn, bad.setting, bad.err;
        n := n + 1;
    end loop;
    if n > 0 then
        raise exception 'FAIL: % function setting(s) need a superuser; clear or set them in the body with set_config instead', n;
    end if;
    raise notice 'ok - every function SET clause can be declared by a non-superuser (the canary is refused)';
end $$;
-- What replaced those clauses (forget_account_feedback and authorize_account_deletion) clears and
-- restores the claims at run time with set_config, which a non-superuser may do.
set local role kova_hosted_postgres;
select set_config('request.jwt.claims', '', true), set_config('request.jwt.claim', '', true), set_config('request.jwt.claim.sub', '', true);
reset role;
rollback;
