-- Server-side deletion authorization and feedback screenshot ownership on both schema paths.
\set ON_ERROR_STOP 1
begin;
-- Both deletion paths lock the account before reading its identities (the Apple check) and
-- before sweeping its feedback. Tower keeps its own delete_my_account (schema_compatibility.sh
-- checks iOS leaves it alone); its order is Tower's to keep.
do $$
declare
    self_delete text := pg_get_functiondef('public.delete_my_account()'::regprocedure);
    service_delete text := pg_get_functiondef(
        'public.delete_account_queuing_revocation(uuid,uuid,text,text,text)'::regprocedure);
    tower_self_delete boolean := to_regprocedure('kova_private.session_live()') is not null
        and self_delete !~ 'assert_account_deletion_allowed';
begin
    if position('for update' in service_delete) = 0
       or position('for update' in service_delete) > position('provider = ''apple''' in service_delete)
       or position('for update' in service_delete) > position('forget_account_feedback' in service_delete) then
        raise exception 'delete_account_queuing_revocation must lock the account before its Apple check and feedback sweep';
    end if;
    if position('for update' in self_delete) = 0
       or position('for update' in self_delete) > position('forget_account_feedback' in self_delete)
       or (not tower_self_delete
           and position('for update' in self_delete) > position('provider = ''apple''' in self_delete)) then
        raise exception 'delete_my_account must lock the account before its Apple check and feedback sweep';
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
-- Pointed at the other account's upload, as a row written before the insert policy checked the
-- uploader could be (Tower's bind trigger would refuse it now, so it goes in with triggers off):
-- deleting this account must leave that file alone.
-- And a report named after its own id whose file another account uploaded first.
set local session_replication_role = replica;
insert into public.feedback (id, user_id, kind, message, screenshot_path) values
    ('00000000-0000-4000-8000-00000000009b', '00000000-0000-0000-0000-000000000091', 'bug', 'names someone else''s screenshot',
     '00000000-0000-4000-8000-00000000009a.jpg'),
    ('00000000-0000-4000-8000-00000000009c', '00000000-0000-0000-0000-000000000091', 'bug', 'its id, someone else''s file',
     '00000000-0000-4000-8000-00000000009c.jpg');
insert into storage.objects (bucket_id, name, owner_id) values
    ('feedback-screenshots', '00000000-0000-4000-8000-00000000009c.jpg', '00000000-0000-0000-0000-000000000092');
set local session_replication_role = origin;

-- Stand-alone insert policy: a report attributed to an account may name only a screenshot that
-- account uploaded. (Under Tower, 0027's own policy and screenshot checks apply.)
select to_regprocedure('kova_private.api_grants()') is null as standalone \gset
\if :standalone
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-000000000092","role":"authenticated"}', true);
do $$ begin
    begin
        insert into public.feedback (id, user_id, kind, message, screenshot_path) values
            ('00000000-0000-4000-8000-0000000000b1', '00000000-0000-0000-0000-000000000092', 'bug', 'steal',
             '00000000-0000-4000-8000-000000000095.jpg');
        raise exception 'feedback named another account''s screenshot';
    exception when insufficient_privilege then null;
    end;
    begin
        insert into public.feedback (id, user_id, kind, message, screenshot_path) values
            ('00000000-0000-4000-8000-0000000000b2', '00000000-0000-0000-0000-000000000092', 'bug', 'not uploaded',
             '00000000-0000-4000-8000-0000000000b2.jpg');
        raise exception 'feedback named a screenshot nobody uploaded';
    exception when insufficient_privilege then null;
    end;
    -- Its own upload, and a report with no screenshot, still go through.
    insert into public.feedback (id, user_id, kind, message, screenshot_path) values
        ('00000000-0000-4000-8000-0000000000b3', '00000000-0000-0000-0000-000000000092', 'bug', 'mine',
         '00000000-0000-4000-8000-00000000009a.jpg'),
        ('00000000-0000-4000-8000-0000000000b4', '00000000-0000-0000-0000-000000000092', 'idea', 'no screenshot', null);
end $$;
reset role;
delete from public.feedback where id in ('00000000-0000-4000-8000-0000000000b3', '00000000-0000-4000-8000-0000000000b4');
\endif

-- Stand-alone: a report with no account names only its own '<id>.jpg', uploaded signed out with
-- the digest of the proof its insert carries (as Tower 0027's bind trigger requires). A signed-in
-- sender leaving user_id empty gets no more than that. Uploads are capped per hour.
\if :standalone
savepoint anonymous_screenshots;
insert into storage.objects (bucket_id, name, owner_id, user_metadata) values
    ('feedback-screenshots', '00000000-0000-4000-8000-0000000000b5.jpg', null,
     jsonb_build_object('kova_feedback_proof', encode(sha256(convert_to('0123456789abcdef0123456789abcdef', 'UTF8')), 'hex'))),
    ('feedback-screenshots', '00000000-0000-4000-8000-0000000000b7.jpg', null,
     jsonb_build_object('kova_feedback_proof', encode(sha256(convert_to('0123456789abcdef0123456789abcdef', 'UTF8')), 'hex'))),
    ('feedback-screenshots', '00000000-0000-4000-8000-0000000000b9.jpg', '00000000-0000-0000-0000-000000000092', null);
set local role anon;
select set_config('request.jwt.claims', '{"role":"anon"}', true);
select set_config('request.headers', '{"x-kova-screenshot-proof":"0123456789abcdef0123456789abcdef"}', true);
do $$ begin
    -- Its own screenshot, proven: filed.
    insert into public.feedback (id, user_id, kind, message, screenshot_path) values
        ('00000000-0000-4000-8000-0000000000b5', null, 'bug', 'signed out, own screenshot',
         '00000000-0000-4000-8000-0000000000b5.jpg');
    begin
        insert into public.feedback (id, user_id, kind, message, screenshot_path) values
            ('00000000-0000-4000-8000-0000000000b6', null, 'bug', 'claims an account''s screenshot',
             '00000000-0000-4000-8000-000000000095.jpg');
        raise exception 'an anonymous report named an account''s screenshot';
    exception when insufficient_privilege then null;
    end;
    begin
        insert into public.feedback (id, user_id, kind, message, screenshot_path) values
            ('00000000-0000-4000-8000-0000000000b9', null, 'bug', 'its id, an account''s upload',
             '00000000-0000-4000-8000-0000000000b9.jpg');
        raise exception 'an anonymous report named a signed-in upload under its own id';
    exception when insufficient_privilege then null;
    end;
end $$;
select set_config('request.headers', '{"x-kova-screenshot-proof":"ffffffffffffffffffffffffffffffff"}', true);
do $$ begin
    begin
        insert into public.feedback (id, user_id, kind, message, screenshot_path) values
            ('00000000-0000-4000-8000-0000000000b7', null, 'bug', 'wrong proof',
             '00000000-0000-4000-8000-0000000000b7.jpg');
        raise exception 'an anonymous report bound a screenshot without its proof';
    exception when insufficient_privilege then null;
    end;
end $$;
reset role;
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-000000000092","role":"authenticated"}', true);
select set_config('request.headers', '{"x-kova-screenshot-proof":"0123456789abcdef0123456789abcdef"}', true);
do $$ begin
    begin
        insert into public.feedback (id, user_id, kind, message, screenshot_path) values
            ('00000000-0000-4000-8000-0000000000b8', null, 'bug', 'signed in, user_id left empty',
             '00000000-0000-4000-8000-00000000009a.jpg');
        raise exception 'a signed-in sender filed anonymously with a screenshot not its own <id>.jpg';
    exception when insufficient_privilege then null;
    end;
    begin
        insert into public.feedback (id, user_id, kind, message, screenshot_path) values
            ('00000000-0000-4000-8000-0000000000ba', null, 'bug', 'signed in, empty user_id, someone''s file',
             '00000000-0000-4000-8000-000000000095.jpg');
        raise exception 'a signed-in sender filed anonymously naming another account''s screenshot';
    exception when insufficient_privilege then null;
    end;
end $$;
reset role;
select set_config('request.headers', '', true);
rollback to savepoint anonymous_screenshots;

-- Upload quota: an account's uploads stop at 10 an hour, signed-out ones at 30 between them.
savepoint upload_quota;
set local role anon;
do $$ begin
    begin
        insert into storage.objects(bucket_id, name) values ('feedback-screenshots', 'not-a-uuid.jpg');
        raise exception 'non-UUID screenshot name accepted';
    exception when insufficient_privilege then null;
    end;
end $$;
reset role;
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-000000000092","role":"authenticated"}', true);
do $$ declare i integer; begin
    for i in 1..20 loop
        begin
            insert into storage.objects (bucket_id, name, owner_id)
            values ('feedback-screenshots', gen_random_uuid()::text || '.jpg', '00000000-0000-0000-0000-000000000092');
        exception when insufficient_privilege then exit;
        end;
    end loop;
end $$;
reset role;
set local role anon;
select set_config('request.jwt.claims', '{"role":"anon"}', true);
do $$ declare i integer; begin
    for i in 1..40 loop
        begin
            insert into storage.objects (bucket_id, name, owner_id) values ('feedback-screenshots', gen_random_uuid()::text || '.jpg', null);
        exception when insufficient_privilege then exit;
        end;
    end loop;
end $$;
reset role;
do $$ begin
    if (select count(*) from storage.objects where bucket_id = 'feedback-screenshots' and created_at > now() - interval '1 hour'
          and owner_id = '00000000-0000-0000-0000-000000000092') <> 10 then
        raise exception 'an account uploaded past 10 screenshots an hour (or was stopped short)';
    end if;
    if (select count(*) from storage.objects where bucket_id = 'feedback-screenshots' and created_at > now() - interval '1 hour'
          and owner_id is null and owner is null) <> 30 then
        raise exception 'signed-out uploads went past 30 an hour (or were stopped short)';
    end if;
    -- Another bucket is not counted or capped.
    insert into storage.buckets (id, name) values ('other', 'other') on conflict (id) do nothing;
    insert into storage.objects (bucket_id, name, owner_id) values ('other', 'quota-other.jpg', null);
end $$;
rollback to savepoint upload_quota;
\else
do $$ begin
    if exists (select 1 from pg_trigger where tgrelid = 'storage.objects'::regclass and tgname = 'kova_limit_screenshot_uploads') then
        raise exception 'the stand-alone upload quota is installed beside Tower''s upload guard';
    end if;
    if exists (select 1 from pg_policy where polrelid = 'public.feedback'::regclass
               and pg_get_expr(polwithcheck, polrelid) like '%proven_anonymous%') then
        raise exception 'the stand-alone anonymous screenshot check replaced Tower''s feedback policy';
    end if;
end $$;
\endif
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
-- A stale claim.sub (auth.uid() reads it first) is cleared for the check, and the caller's claims come back
-- on return. Done in the body: a `set request.jwt.*` clause on the function is refused on hosted Supabase.
select set_config('request.jwt.claims', '{"role":"service_role"}', true),
       set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000092', true);
select public.authorize_account_deletion('00000000-0000-0000-0000-000000000091',
    '00000000-0000-0000-0000-000000000093', 'aal1');
do $$ begin
    if current_setting('request.jwt.claims') <> '{"role":"service_role"}'
       or current_setting('request.jwt.claim.sub') <> '00000000-0000-0000-0000-000000000092' then
        raise exception 'authorize_account_deletion left the target''s claims in place of the caller''s';
    end if;
end $$;
-- A refused check the caller catches (a session that does not exist): the target's claims go with the aborted
-- subtransaction, so all three of the caller's are back although the restore at the end never ran.
select set_config('request.jwt.claim', 'caller-claim', true);
do $$ begin
    begin
        perform public.authorize_account_deletion('00000000-0000-0000-0000-000000000091',
            '00000000-0000-0000-0000-0000000000ff', 'aal1');
        raise exception 'authorize_account_deletion accepted a session that does not exist';
    exception when insufficient_privilege then null;
    end;
    if current_setting('request.jwt.claims') <> '{"role":"service_role"}'
       or current_setting('request.jwt.claim') <> 'caller-claim'
       or current_setting('request.jwt.claim.sub') <> '00000000-0000-0000-0000-000000000092' then
        raise exception 'a caught refusal in authorize_account_deletion left the target''s claims behind';
    end if;
end $$;
select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claim', '', true);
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
               or id in ('00000000-0000-4000-8000-000000000095', '00000000-0000-4000-8000-000000000096',
                         '00000000-0000-4000-8000-00000000009b', '00000000-0000-4000-8000-00000000009c')) then
        raise exception 'the deleted account''s feedback was kept';
    end if;
    if not exists (select 1 from public.feedback where id = '00000000-0000-4000-8000-000000000097') then
        raise exception 'another account''s feedback was deleted';
    end if;
    if (select array_agg(name order by name) from public.pending_screenshot_deletions)
       is distinct from array['00000000-0000-4000-8000-000000000095.jpg', '00000000-0000-4000-8000-000000000099.jpg'] then
        raise exception 'the account''s screenshots (bound, and uploaded without a feedback row) were not both queued, or another account''s was';
    end if;
    if not exists (select 1 from storage.objects where name = '00000000-0000-4000-8000-00000000009a.jpg') then
        raise exception 'fixture: the other account''s screenshot is gone';
    end if;
    if to_regclass('kova_private.screenshot_tombstones') is not null then
        if exists (select 1 from kova_private.screenshot_tombstones
                   where name in ('00000000-0000-4000-8000-00000000009a.jpg', '00000000-0000-4000-8000-00000000009c.jpg')) then
            raise exception 'the other account''s screenshot was tombstoned by this deletion';
        end if;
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

-- An account deleted without the RPCs (the dashboard's Delete user, Auth's admin API): its
-- feedback goes with it and its screenshot is queued, by the auth.users trigger (Tower's under
-- Tower, the same one stand-alone).
select set_config('request.jwt.claims', '', true);
insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000a5', 'ios-dashboard@kova.test');
insert into storage.objects (bucket_id, name, owner_id) values
    ('feedback-screenshots', '00000000-0000-4000-8000-0000000000c1.jpg', '00000000-0000-0000-0000-0000000000a5');
insert into public.feedback (id, user_id, kind, message, contact, screenshot_path) values
    ('00000000-0000-4000-8000-0000000000c1', '00000000-0000-0000-0000-0000000000a5', 'bug', 'deleted from the dashboard',
     'dashboard@kova.test', '00000000-0000-4000-8000-0000000000c1.jpg');
delete from auth.users where id = '00000000-0000-0000-0000-0000000000a5';
do $$ begin
    if (select count(*) from pg_trigger where tgrelid = 'auth.users'::regclass and tgname = 'kova_forget_feedback') <> 1 then
        raise exception 'auth.users has no single kova_forget_feedback trigger';
    end if;
    if exists (select 1 from public.feedback where id = '00000000-0000-4000-8000-0000000000c1') then
        raise exception 'a dashboard deletion left the account''s feedback behind';
    end if;
    if not exists (select 1 from public.pending_screenshot_deletions where name = '00000000-0000-4000-8000-0000000000c1.jpg') then
        raise exception 'a dashboard deletion left the account''s screenshot unqueued';
    end if;
end $$;

-- Re-applying the schema left admin edits to seeded rows alone (schema_compatibility.sh edits
-- them between the two applies).
do $$ begin
    if (select enabled from public.incident_feeds where url = 'https://api.depot.fdot.gov/wzdx-latest') is distinct from false
       or (select radius_m from public.venues where short_name = 'LEGOLAND') is distinct from 777
       or (select enabled from public.venues where short_name = 'LEGOLAND') is distinct from false then
        raise exception 'the schema re-seed overwrote an admin edit';
    end if;
end $$;

-- The sync_snapshots contract is supabase/tests/sync_contract.sql, run beside this file.
rollback;
