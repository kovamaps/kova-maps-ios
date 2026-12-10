-- Apply after schema.sql, as the database owner in Supabase SQL Editor.
-- Existing iOS read/write policies remain in place. No service key is used by the web app.
--
-- traffic_reports: schema.sql (like Tower's migration 0027) moves the table to
-- kova_private.traffic_reports and leaves public.traffic_reports as a masking view, which
-- can't take row-level security or policies. So the admin policies below skip any name that's
-- a view, and the admin overview and stats count reports from the private table (the view
-- would show an admin only the last two hours, with other reporters masked). Where Tower's
-- 0027 owns these objects, Tower's own admin access applies.
begin;

create table if not exists public.admin_users (
    user_id uuid primary key references auth.users(id) on delete cascade,
    added_at timestamptz not null default now()
);
alter table public.admin_users enable row level security;
revoke all on public.admin_users from public, anon, authenticated;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.admin_users where user_id = auth.uid()); $$;
revoke all on function public.is_admin() from public;
grant execute on function public.is_admin() to anon, authenticated;

alter table public.feedback add column if not exists status text not null default 'new';
alter table public.feedback add column if not exists admin_note text;
do $$ begin
    if not exists (select 1 from pg_constraint where conrelid = 'public.feedback'::regclass
        and conname = 'feedback_status_check') then
        alter table public.feedback add constraint feedback_status_check check (status in ('new', 'seen', 'done'));
    end if;
end $$;

-- Column grants prevent API clients from rewriting submitted feedback.
grant select on public.feedback, public.traffic_reports, public.sync_snapshots,
    public.venues, public.incident_feeds to authenticated;
revoke update on public.feedback from public, anon, authenticated;
grant update (status, admin_note) on public.feedback to authenticated;
-- New feedback cannot forge triage metadata, even through the existing insert policy.
revoke insert on public.feedback from public, anon, authenticated;
grant insert (id, created_at, user_id, kind, message, contact, diagnostics, screenshot_path)
    on public.feedback to anon, authenticated;
grant insert, update on public.venues, public.incident_feeds to authenticated;

do $$ declare t text; begin
    foreach t in array array['feedback', 'traffic_reports', 'sync_snapshots', 'venues', 'incident_feeds'] loop
        -- A view (the masked traffic_reports) takes no row-level security or policies.
        if (select relkind from pg_class where oid = to_regclass('public.' || t)) not in ('r', 'p') then
            continue;
        end if;
        execute format('alter table public.%I enable row level security', t);
        execute format('drop policy if exists "Admins read" on public.%I', t);
        execute format('create policy "Admins read" on public.%I for select to authenticated using ((select public.is_admin()))', t);
    end loop;
    foreach t in array array['feedback', 'venues', 'incident_feeds'] loop
        execute format('drop policy if exists "Admins update" on public.%I', t);
        execute format('create policy "Admins update" on public.%I for update to authenticated using ((select public.is_admin())) with check ((select public.is_admin()))', t);
    end loop;
    foreach t in array array['venues', 'incident_feeds'] loop
        execute format('drop policy if exists "Admins insert" on public.%I', t);
        execute format('create policy "Admins insert" on public.%I for insert to authenticated with check ((select public.is_admin()))', t);
    end loop;
end $$;

drop policy if exists "Admins read feedback screenshots" on storage.objects;
create policy "Admins read feedback screenshots" on storage.objects for select to authenticated
    using (bucket_id = 'feedback-screenshots' and (select public.is_admin()));

create or replace function public.admin_user_overview()
returns table (
    user_id uuid, email text, created_at timestamptz, last_sign_in_at timestamptz,
    provider text, reports_count bigint, has_sync boolean, sync_updated_at timestamptz
)
language plpgsql stable security definer set search_path = ''
as $$ begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    return query
        select u.id, u.email::text, u.created_at, u.last_sign_in_at,
            u.raw_app_meta_data->>'provider', coalesce(r.n, 0::bigint),
            s.user_id is not null, s.updated_at
        from auth.users u
        left join (select t.user_id, count(*) n from kova_private.traffic_reports t group by t.user_id) r on r.user_id = u.id
        left join public.sync_snapshots s on s.user_id = u.id;
end $$;

create or replace function public.admin_stats()
returns json language plpgsql stable security definer set search_path = ''
as $$ begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    return json_build_object(
        'total_users', (select count(*) from auth.users),
        'users_new_7d', (select count(*) from auth.users where created_at >= now() - interval '7 days'),
        'users_new_30d', (select count(*) from auth.users where created_at >= now() - interval '30 days'),
        'users_signed_in_7d', (select count(*) from auth.users where last_sign_in_at >= now() - interval '7 days'),
        'feedback_by_kind', (select coalesce(json_object_agg(kind, n), '{}'::json) from (select kind, count(*) n from public.feedback group by kind) x),
        'feedback_by_status', (select coalesce(json_object_agg(status, n), '{}'::json) from (select status, count(*) n from public.feedback group by status) x),
        'reports_24h_by_kind', (select coalesce(json_object_agg(kind, n), '{}'::json) from (select kind, count(*) n from kova_private.traffic_reports where created_at >= now() - interval '24 hours' group by kind) x),
        'reports_7d_by_kind', (select coalesce(json_object_agg(kind, n), '{}'::json) from (select kind, count(*) n from kova_private.traffic_reports where created_at >= now() - interval '7 days' group by kind) x),
        'venues_count', (select count(*) from public.venues),
        'feeds_count', (select count(*) from public.incident_feeds)
    );
end $$;
revoke all on function public.admin_user_overview(), public.admin_stats() from public;
grant execute on function public.admin_user_overview(), public.admin_stats() to anon, authenticated;

do $$ declare developer_id uuid; begin
    select id into developer_id from auth.users where email = 'danielantigua06@gmail.com';
    if developer_id is null then
        raise notice 'Developer account not found; sign up, then rerun admin.sql or insert its user ID into admin_users.';
    else
        insert into public.admin_users(user_id) values (developer_id) on conflict do nothing;
        raise notice 'Developer admin access is configured.';
    end if;
end $$;
commit;
