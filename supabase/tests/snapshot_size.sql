-- Standalone only. Each JSON array adds four bytes around its ASCII string.
\set ON_ERROR_STOP 1
begin;
insert into auth.users(id, email) values ('00000000-0000-4000-8000-000000000125', 'snapshot-size@kova.test');
do $$
declare
    owner_id uuid := '00000000-0000-4000-8000-000000000125';
    half_snapshot jsonb := jsonb_build_array(repeat('a', 524284));
    failed_constraint text;
begin
    insert into public.sync_snapshots(user_id, favorites, recents)
    values (owner_id, half_snapshot, half_snapshot);
    begin
        update public.sync_snapshots
        set recents = jsonb_build_array(repeat('a', 524285)), updated_at = now() + interval '1 second'
        where user_id = owner_id;
        raise exception 'Standalone snapshot exceeded 1 MiB';
    exception when check_violation then
        get stacked diagnostics failed_constraint = constraint_name;
        if failed_constraint is distinct from 'standalone_snapshot_size' then raise; end if;
    end;
end $$;
rollback;
