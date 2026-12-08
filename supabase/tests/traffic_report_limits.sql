-- Run on a disposable standalone Supabase database after schema.sql.
begin;
insert into auth.users (id, created_at) values
    ('00000000-0000-0000-0000-000000000091', now() - interval '1 hour'),
    ('00000000-0000-0000-0000-000000000092', now() - interval '2 days');

set local role authenticated;
do $test$
declare
    new_user uuid := '00000000-0000-0000-0000-000000000091';
    established_user uuid := '00000000-0000-0000-0000-000000000092';
begin
    perform set_config('request.jwt.claim.sub', new_user::text, true);
    perform set_config('request.jwt.claims', json_build_object('sub', new_user)::text, true);
    for i in 1..3 loop
        insert into public.traffic_reports (kind, latitude, longitude) values ('Hazard', 0, 0);
    end loop;
    delete from public.traffic_reports where user_id = new_user;
    begin
        insert into public.traffic_reports (kind, latitude, longitude) values ('Hazard', 0, 0);
        raise exception 'New account exceeded three reports after withdrawing its reports';
    exception when sqlstate 'PT429' then null;
    end;

    perform set_config('request.jwt.claim.sub', established_user::text, true);
    perform set_config('request.jwt.claims', json_build_object('sub', established_user)::text, true);
    for i in 1..10 loop
        insert into public.traffic_reports (kind, latitude, longitude) values ('Hazard', 0, 0);
    end loop;
    begin
        insert into public.traffic_reports (kind, latitude, longitude) values ('Hazard', 0, 0);
        raise exception 'Established account exceeded ten reports';
    exception when sqlstate 'PT429' then null;
    end;
end $test$;
reset role;

update kova_private.traffic_report_limits set window_start = window_start - interval '1 hour';
set local role authenticated;
insert into public.traffic_reports (kind, latitude, longitude) values ('Hazard', 0, 0);
reset role;

do $test$ begin
    if has_table_privilege('authenticated', 'kova_private.traffic_report_limits', 'select,insert,update,delete') then
        raise exception 'Authenticated clients have access to the private rate counters';
    end if;
    if (select hits from kova_private.traffic_report_limits where user_id = '00000000-0000-0000-0000-000000000092')
        is distinct from 1 then
        raise exception 'The next hour should start a new count';
    end if;
end $test$;
rollback;
