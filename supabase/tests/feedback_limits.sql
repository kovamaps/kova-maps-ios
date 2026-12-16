-- Withholding attribution must neither bypass the caller's limit nor use guest slots.
begin;
insert into auth.users(id, email) values ('00000000-0000-4000-8000-000000000123', 'quota@kova.test');
select set_config('request.jwt.claims', '{"sub":"00000000-0000-4000-8000-000000000123","role":"authenticated"}', true);
set local role authenticated;
insert into public.feedback(kind, message) select 'bug', 'unattributed' from generate_series(1, 10);
do $$ begin
    begin
        insert into public.feedback(user_id, kind, message) values (auth.uid(), 'bug', 'eleventh');
        raise exception 'Missing account quota';
    exception when insufficient_privilege then
        if sqlerrm <> 'Feedback limit reached' then raise; end if;
    end;
end $$;
reset role;
select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;
insert into public.feedback(kind, message) select 'bug', 'guest' from generate_series(1, 30);
rollback;
