-- Server-side deletion authorization and sync timestamp contract on both schema paths.
\set ON_ERROR_STOP 1
begin;
-- The user lock must be taken before the feedback sweep in either deletion path.
do $$
declare
    self_delete text := pg_get_functiondef('public.delete_my_account()'::regprocedure);
    service_delete text := pg_get_functiondef(
        'public.delete_account_queuing_revocation(uuid,uuid,text,text,text)'::regprocedure);
begin
    if self_delete !~ 'from auth[.]users where id = auth[.]uid[(][)] for update;[[:space:]]+perform kova_private[.]forget_account_feedback'
       or service_delete !~ 'from auth[.]users where id = target for update;[[:space:]]+perform kova_private[.]forget_account_feedback' then
        raise exception 'deletion must lock the account before sweeping feedback';
    end if;
end $$;
insert into auth.users (id, email) values
    ('00000000-0000-0000-0000-000000000091', 'ios-apple@kova.test'),
    ('00000000-0000-0000-0000-000000000092', 'ios-sync@kova.test');
insert into auth.sessions (id, user_id, aal) values
    ('00000000-0000-0000-0000-000000000093', '00000000-0000-0000-0000-000000000091', 'aal1');
insert into auth.identities (user_id, provider) values ('00000000-0000-0000-0000-000000000091', 'apple');
-- Feedback the account sent, one with a screenshot it uploaded, and someone else's.
insert into storage.objects (bucket_id, name, owner_id) values
    ('feedback-screenshots', '00000000-0000-4000-8000-000000000095.jpg', '00000000-0000-0000-0000-000000000091'),
    -- Uploaded by the account before its feedback row was written (the row never arrived).
    ('feedback-screenshots', '00000000-0000-4000-8000-000000000099.jpg', '00000000-0000-0000-0000-000000000091'),
    -- Someone else's upload with no row yet: not the deleted account's.
    ('feedback-screenshots', '00000000-0000-4000-8000-00000000009a.jpg', '00000000-0000-0000-0000-000000000092');
insert into public.feedback (id, user_id, kind, message, screenshot_path) values
    ('00000000-0000-4000-8000-000000000095', '00000000-0000-0000-0000-000000000091', 'bug', 'mine, with a screenshot',
     '00000000-0000-4000-8000-000000000095.jpg'),
    ('00000000-0000-4000-8000-000000000096', '00000000-0000-0000-0000-000000000091', 'idea', 'mine', null),
    ('00000000-0000-4000-8000-000000000097', '00000000-0000-0000-0000-000000000092', 'idea', 'someone else''s', null);
do $$ begin
    if (select screenshot_path from public.feedback where id = '00000000-0000-4000-8000-000000000095')
       is distinct from '00000000-0000-4000-8000-000000000095.jpg' then
        raise exception 'fixture: the screenshot was not bound to its feedback';
    end if;
end $$;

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

-- The deleted account's feedback went with it, its screenshot queued for the Storage API (and,
-- under Tower, tombstoned); other feedback stayed, and no audit row copied a message.
do $$ begin
    if exists (select 1 from public.feedback where user_id = '00000000-0000-0000-0000-000000000091'
               or id in ('00000000-0000-4000-8000-000000000095', '00000000-0000-4000-8000-000000000096')) then
        raise exception 'the deleted account''s feedback was kept';
    end if;
    if not exists (select 1 from public.feedback where id = '00000000-0000-4000-8000-000000000097') then
        raise exception 'another account''s feedback was deleted';
    end if;
    if (select array_agg(name order by name) from public.pending_screenshot_deletions)
       is distinct from array['00000000-0000-4000-8000-000000000095.jpg', '00000000-0000-4000-8000-000000000099.jpg'] then
        raise exception 'the account''s screenshots (bound, and uploaded without a feedback row) were not both queued, or another account''s was';
    end if;
    if to_regclass('kova_private.screenshot_tombstones') is not null then
        if not exists (select 1 from kova_private.screenshot_tombstones where name = '00000000-0000-4000-8000-000000000095.jpg') then
            raise exception 'the screenshot was not tombstoned under Tower';
        end if;
        if exists (select 1 from public.admin_audit_log where target_type = 'feedback'
                   and target_id in ('00000000-0000-4000-8000-000000000095', '00000000-0000-4000-8000-000000000096')) then
            raise exception 'the audit log kept a deleted message';
        end if;
    end if;
    if has_table_privilege('authenticated', 'public.pending_screenshot_deletions', 'select')
       or has_table_privilege('anon', 'public.pending_screenshot_deletions', 'select') then
        raise exception 'the screenshot queue is readable by the browser roles';
    end if;
end $$;

-- Orphan sweep: a screenshot no feedback row points at, older than a day, is queued on a
-- standalone install (the delete-account worker removes it); a newer one waits. Under Tower,
-- whose digest owns the sweep, nothing is queued here. Only the service role may run it.
insert into storage.objects (bucket_id, name, owner_id, created_at) values
    ('feedback-screenshots', '00000000-0000-4000-8000-0000000000a1.jpg', null, now() - interval '2 days'),
    ('feedback-screenshots', '00000000-0000-4000-8000-0000000000a2.jpg', null, now() - interval '1 hour');
do $$ begin
    if has_function_privilege('anon', 'public.queue_orphan_screenshots(integer)', 'execute')
       or has_function_privilege('authenticated', 'public.queue_orphan_screenshots(integer)', 'execute')
       or not has_function_privilege('service_role', 'public.queue_orphan_screenshots(integer)', 'execute') then
        raise exception 'the orphan sweep must be the service role''s only';
    end if;
end $$;
set local role service_role;
do $$
declare queued integer := public.queue_orphan_screenshots(500);
begin
    if to_regprocedure('kova_private.tombstone_screenshot(text)') is not null then
        if queued <> 0 then raise exception 'the iOS orphan sweep ran under Tower'; end if;
    else
        if queued < 1
           or not exists (select 1 from public.pending_screenshot_deletions where name = '00000000-0000-4000-8000-0000000000a1.jpg')
           or exists (select 1 from public.pending_screenshot_deletions where name = '00000000-0000-4000-8000-0000000000a2.jpg')
           or exists (select 1 from public.pending_screenshot_deletions where name = '00000000-0000-4000-8000-000000000097.jpg') then
            raise exception 'the orphan sweep queued the wrong screenshots';
        end if;
    end if;
end $$;
reset role;

-- The plain-RPC path (no Apple identity) deletes feedback the same way.
insert into auth.sessions (id, user_id, aal) values
    ('00000000-0000-0000-0000-000000000098', '00000000-0000-0000-0000-000000000092', 'aal1');
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-000000000092","session_id":"00000000-0000-0000-0000-000000000098","aal":"aal1","role":"authenticated"}', true);
select public.delete_my_account();
reset role;
do $$ begin
    if exists (select 1 from public.feedback where id = '00000000-0000-4000-8000-000000000097')
       or exists (select 1 from auth.users where id = '00000000-0000-0000-0000-000000000092') then
        raise exception 'delete_my_account kept the account or its feedback';
    end if;
end $$;

insert into auth.users (id, email) values ('00000000-0000-0000-0000-000000000092', 'ios-sync@kova.test');

-- Re-applying the schema left admin edits to seeded rows alone (schema_compatibility.sh edits
-- them between the two applies).
do $$ begin
    if (select enabled from public.incident_feeds where url = 'https://api.depot.fdot.gov/wzdx-latest') is distinct from false
       or (select radius_m from public.venues where short_name = 'LEGOLAND') is distinct from 777
       or (select enabled from public.venues where short_name = 'LEGOLAND') is distinct from false then
        raise exception 'the schema re-seed overwrote an admin edit';
    end if;
end $$;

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
