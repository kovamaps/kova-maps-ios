-- The shared sync_snapshots contract (iOS, Android, web and Tower), checked by behaviour so a
-- clamp, a looser tolerance or a client-set version fails it whichever schema installed it:
-- - newest wins: an older write, or a different one at the same time, is refused with 40001;
-- - a time up to 5 minutes ahead of the database clock is stored exactly as sent (never clamped);
-- - more than 5 minutes ahead is refused with 23514 and DETAIL `server_time=<ISO>`;
-- - `version` is the database's: 1 on insert, +1 per changing update, kept on an identical rewrite.
-- Run by schema_compatibility.sh after each schema lands (iOS alone, Tower alone once it adopts
-- the contract, and iOS over Tower). Rolls back.
\set ON_ERROR_STOP 1
begin;
insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000c1', 'sync-contract@kova.test');
do $$
declare stamp timestamptz := now() + interval '4 minutes';
    echoed timestamptz;
    revision bigint;
    details text;
    clock timestamptz;
begin
    if exists (select 1 from pg_trigger where tgrelid = 'public.sync_snapshots'::regclass and not tgisinternal
               and tgname = 'sync_snapshots_touch') then
        raise exception 'contract: the sync_snapshots_touch clamp is installed';
    end if;
    -- Inside the tolerance: stored as sent, version from the database whatever the client says.
    insert into public.sync_snapshots (user_id, updated_at, version) values ('00000000-0000-0000-0000-0000000000c1', stamp, 41)
    returning updated_at, version into echoed, revision;
    if echoed is distinct from stamp then raise exception 'contract: a time inside the tolerance was rewritten (% -> %)', stamp, echoed; end if;
    if revision is distinct from 1 then raise exception 'contract: insert version is %, not 1', revision; end if;
    update public.sync_snapshots set updated_at = stamp + interval '1 millisecond', favorites = '["a"]', version = 99
    where user_id = '00000000-0000-0000-0000-0000000000c1'
    returning updated_at, version into echoed, revision;
    if echoed is distinct from stamp + interval '1 millisecond' or revision is distinct from 2 then
        raise exception 'contract: a newer write was rewritten (time %, version %)', echoed, revision;
    end if;
    -- The same write again keeps the version.
    update public.sync_snapshots set updated_at = stamp + interval '1 millisecond', favorites = '["a"]'
    where user_id = '00000000-0000-0000-0000-0000000000c1' returning version into revision;
    if revision is distinct from 2 then raise exception 'contract: an identical rewrite bumped the version'; end if;
    -- Older, or different at the same time: 40001.
    begin
        update public.sync_snapshots set updated_at = stamp where user_id = '00000000-0000-0000-0000-0000000000c1';
        raise exception 'contract: an older write was accepted';
    exception when serialization_failure then null;
    end;
    begin
        update public.sync_snapshots set favorites = '["b"]' where user_id = '00000000-0000-0000-0000-0000000000c1';
        raise exception 'contract: a different write at the same time was accepted';
    exception when serialization_failure then null;
    end;
    -- Past the tolerance: 23514 with the server's time, on insert and update.
    begin
        update public.sync_snapshots set updated_at = now() + interval '5 minutes 1 second'
        where user_id = '00000000-0000-0000-0000-0000000000c1';
        raise exception 'contract: a time past the tolerance was accepted';
    exception when check_violation then
        get stacked diagnostics details = pg_exception_detail;
        if details not like 'server_time=%' then raise exception 'contract: clock refusal without server_time= (%)', details; end if;
        clock := substr(details, length('server_time=') + 1)::timestamptz;
        if abs(extract(epoch from clock - now())) > 1 then raise exception 'contract: server_time % is not the database clock', clock; end if;
    end;
    delete from public.sync_snapshots where user_id = '00000000-0000-0000-0000-0000000000c1';
    begin
        insert into public.sync_snapshots (user_id, updated_at) values ('00000000-0000-0000-0000-0000000000c1', now() + interval '10 years');
        raise exception 'contract: a far-future insert was accepted (or clamped)';
    exception when check_violation then
        get stacked diagnostics details = pg_exception_detail;
        if details not like 'server_time=%' then raise exception 'contract: insert refusal without server_time='; end if;
    end;
    -- Tower's size cap, where Tower is installed, still holds on a newer write.
    if exists (select 1 from pg_constraint where conrelid = 'public.sync_snapshots'::regclass and conname = 'sync_snapshots_size_cap')
       or to_regprocedure('kova_private.mfa_ok()') is not null then
        insert into public.sync_snapshots (user_id, updated_at) values ('00000000-0000-0000-0000-0000000000c1', now());
        begin
            update public.sync_snapshots set updated_at = now() + interval '1 second',
                favorites = (select jsonb_agg(repeat(md5(g::text), 40)) from generate_series(1, 2000) g)
            where user_id = '00000000-0000-0000-0000-0000000000c1';
            raise exception 'contract: Tower size cap was lost';
        exception when check_violation then
            get stacked diagnostics details = constraint_name;
            if details is distinct from 'sync_snapshots_size_cap' then raise; end if;
        end;
    end if;
end $$;
rollback;
