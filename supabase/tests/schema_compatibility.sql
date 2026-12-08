-- Server-side deletion authorization and sync timestamp contract on both schema paths.
\set ON_ERROR_STOP 1
begin;
insert into auth.users (id, email) values
    ('00000000-0000-0000-0000-000000000091', 'ios-apple@kova.test'),
    ('00000000-0000-0000-0000-000000000092', 'ios-sync@kova.test');
insert into auth.sessions (id, user_id, aal) values
    ('00000000-0000-0000-0000-000000000093', '00000000-0000-0000-0000-000000000091', 'aal1');
insert into auth.identities (user_id, provider) values ('00000000-0000-0000-0000-000000000091', 'apple');

do $$ begin
    if has_function_privilege('authenticated', 'public.delete_account_queuing_revocation(uuid,uuid,text,text,text)', 'execute')
       or has_function_privilege('authenticated', 'public.authorize_account_deletion(uuid,uuid,text)', 'execute')
       or has_function_privilege('anon', 'public.authorize_account_deletion(uuid,uuid,text)', 'execute')
       or to_regprocedure('public.delete_account_queuing_revocation(uuid,text,text)') is not null then
        raise exception 'unexpected deletion RPC exposure';
    end if;
end $$;

set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-000000000091","session_id":"00000000-0000-0000-0000-000000000093","aal":"aal1","role":"authenticated"}', true);
do $$ begin
    begin
        perform public.delete_my_account();
        raise exception 'direct RPC deleted an Apple account';
    exception when insufficient_privilege then null;
    end;
end $$;
reset role;

set local role service_role;
select public.authorize_account_deletion('00000000-0000-0000-0000-000000000091',
    '00000000-0000-0000-0000-000000000093', 'aal1');
reset role;

-- A revoked session is rejected again in the service transaction, even after a successful preflight.
delete from auth.sessions where id = '00000000-0000-0000-0000-000000000093';
set local role service_role;
select set_config('request.jwt.claims', '{"role":"service_role"}', true);
do $$ begin
    begin
        perform public.delete_account_queuing_revocation('00000000-0000-0000-0000-000000000091',
            '00000000-0000-0000-0000-000000000093', 'aal1', 'com.example', 'fixture');
        raise exception 'service RPC accepted a revoked session';
    exception when insufficient_privilege then null;
    end;
end $$;
reset role;
insert into auth.sessions (id, user_id, aal) values
    ('00000000-0000-0000-0000-000000000093', '00000000-0000-0000-0000-000000000091', 'aal1');

-- Tower members must pass the real 0027 approval checks in both paths.
do $$ begin
    if to_regprocedure('kova_private.mfa_ok()') is not null then
        insert into public.admin_users (user_id, role) values ('00000000-0000-0000-0000-000000000091', 'editor');
        update kova_private.settings set value = 'true' where key = 'require_admin_mfa';
    end if;
end $$;
select to_regprocedure('kova_private.mfa_ok()') is not null as tower \gset
\if :tower
insert into public.speed_limit_segments (region, source, source_id, mph, path, south, west, north, east) values
    ('ios_test_visible', 'ios_test_visible', 'visible', 45, '[[31,12],[31.1,12.1]]', 12, 31, 12.1, 31.1),
    ('ios_test_hidden', 'ios_test_visible', 'region-hidden', 30, '[[31,12],[31.1,12.1]]', 12, 31, 12.1, 31.1),
    ('ios_test_visible', 'ios_test_hidden', 'source-hidden', 35, '[[31,12],[31.1,12.1]]', 12, 31, 12.1, 31.1);
update public.data_regions set enabled = false
where dataset in ('speed_limits', 'speed_limit_sources') and region = 'ios_test_hidden';
set local role anon;
do $$
declare limits jsonb := public.speed_limits_in_box(12, 31, 12.2, 31.2);
begin
    if jsonb_array_length(limits) <> 1 or limits->0->>'mph' is distinct from '45' then
        raise exception 'speed limit region/source filters were lost: %', limits;
    end if;
end $$;
reset role;
set local role service_role;
do $$ begin
    begin
        perform public.authorize_account_deletion('00000000-0000-0000-0000-000000000091',
            '00000000-0000-0000-0000-000000000093', 'aal1');
        raise exception 'Tower editor passed preflight with AAL1';
    exception when insufficient_privilege then null;
    end;
    begin
        perform public.delete_account_queuing_revocation('00000000-0000-0000-0000-000000000091',
            '00000000-0000-0000-0000-000000000093', 'aal1', 'com.example', 'fixture');
        raise exception 'Tower editor bypassed MFA via the service RPC';
    exception when insufficient_privilege then null;
    end;
    begin
        perform public.delete_account_queuing_revocation('00000000-0000-0000-0000-000000000091',
            '00000000-0000-0000-0000-000000000093', 'aal2', 'com.example', 'fixture');
        raise exception 'an AAL2 claim alone bypassed Tower approval';
    exception when insufficient_privilege then null;
    end;
end $$;
reset role;
insert into auth.mfa_factors (id, user_id, status) values
    ('00000000-0000-0000-0000-000000000094', '00000000-0000-0000-0000-000000000091', 'verified');
insert into kova_private.admin_mfa_approvals (factor_id, user_id, confirmed_at) values
    ('00000000-0000-0000-0000-000000000094', '00000000-0000-0000-0000-000000000091', now());
update auth.sessions set aal = 'aal2', factor_id = '00000000-0000-0000-0000-000000000094'
where id = '00000000-0000-0000-0000-000000000093';
set local role service_role;
select public.authorize_account_deletion('00000000-0000-0000-0000-000000000091',
    '00000000-0000-0000-0000-000000000093', 'aal2');
reset role;
\endif
set local role service_role;
select set_config('request.jwt.claims', '{"role":"service_role"}', true);
do $$
declare job uuid;
begin
    job := public.delete_account_queuing_revocation('00000000-0000-0000-0000-000000000091',
        '00000000-0000-0000-0000-000000000093', 'aal2', 'com.example', 'fixture');
    if not exists (select 1 from public.pending_apple_revocations where id = job) or auth.role() is distinct from 'service_role' then
        raise exception 'the revocation job was not queued or the service claims were not restored';
    end if;
end $$;
reset role;

do $$
declare stamp timestamptz := now() + interval '1 minute';
    echoed timestamptz;
    revision bigint;
    details text;
begin
    insert into public.sync_snapshots (user_id, updated_at) values ('00000000-0000-0000-0000-000000000092', stamp)
    returning updated_at, version into echoed, revision;
    if echoed is distinct from stamp or revision is distinct from 1 then raise exception 'insert timestamp or revision was rewritten'; end if;
    update public.sync_snapshots set updated_at = stamp + interval '1 millisecond'
    where user_id = '00000000-0000-0000-0000-000000000092'
    returning updated_at, version into echoed, revision;
    if echoed is distinct from stamp + interval '1 millisecond' or revision is distinct from 2 then
        raise exception 'update timestamp or revision was rewritten';
    end if;
    if to_regprocedure('kova_private.mfa_ok()') is not null then
        begin
            update public.sync_snapshots set updated_at = stamp + interval '2 milliseconds',
                favorites = (select jsonb_agg(repeat(md5(g::text), 40)) from generate_series(1, 2000) g)
            where user_id = '00000000-0000-0000-0000-000000000092';
            raise exception 'Tower size cap was lost';
        exception when check_violation then
            get stacked diagnostics details = constraint_name;
            if details is distinct from 'sync_snapshots_size_cap' then raise; end if;
        end;
    end if;
    begin
        update public.sync_snapshots set updated_at = stamp where user_id = '00000000-0000-0000-0000-000000000092';
        raise exception 'stale snapshot was accepted';
    exception when serialization_failure then null;
    end;
    begin
        update public.sync_snapshots set updated_at = now() + interval '6 minutes' where user_id = '00000000-0000-0000-0000-000000000092';
        raise exception 'future snapshot was accepted';
    exception when check_violation then
        get stacked diagnostics details = pg_exception_detail;
        if details not like 'server_time=%' then raise exception 'clock refusal missing its server timestamp'; end if;
    end;
end $$;
rollback;
