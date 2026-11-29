-- Phase 7: Dev Requests — a queue of Maintrix change requests that a scheduled Claude routine
-- picks up and ships. Used by the store app apps/devrequests/.
--
-- Who can do what:
--   * dev team members (rows in dev_team) and admins can read every request and submit new ones.
--   * the author can cancel (delete) their own request while it is still queued.
--   * only admins manage the team list.
--   * status/result columns are written by the routine, which connects with full database access
--     (Supabase connector), so no client role can mark a request done or edit its outcome.

create table if not exists dev_team (
  user_id  uuid primary key references profiles(id) on delete cascade,
  added_at timestamptz not null default now()
);
alter table dev_team enable row level security;

create or replace function is_dev() returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null
     and (exists (select 1 from dev_team where user_id = auth.uid()) or coalesce(is_admin(), false));
$$;
revoke all on function is_dev() from public, anon;
grant execute on function is_dev() to authenticated;

drop policy if exists dev_team_read  on dev_team;
drop policy if exists dev_team_admin on dev_team;
create policy dev_team_read  on dev_team for select to authenticated using (is_dev());
create policy dev_team_admin on dev_team for all    to authenticated using (is_admin()) with check (is_admin());

create table if not exists dev_requests (
  id          uuid primary key default gen_random_uuid(),
  created_by  uuid not null default auth.uid() references profiles(id) on delete cascade,
  title       text not null check (char_length(btrim(title)) between 3 and 120),
  details     text not null check (char_length(btrim(details)) between 1 and 4000),
  status      text not null default 'queued'
              check (status in ('queued', 'working', 'done', 'failed', 'rejected')),
  result      text,          -- the routine's summary of what it changed (or why it stopped)
  commit_url  text,          -- link to the commit that shipped it
  revert_of   uuid references dev_requests(id) on delete set null,  -- set when a request undoes another
  created_at  timestamptz not null default now(),
  started_at  timestamptz,
  finished_at timestamptz
);
create index if not exists dev_requests_status_idx on dev_requests (status, created_at);
alter table dev_requests enable row level security;

drop policy if exists devreq_read   on dev_requests;
drop policy if exists devreq_insert on dev_requests;
drop policy if exists devreq_cancel on dev_requests;
create policy devreq_read   on dev_requests for select to authenticated using (is_dev());
create policy devreq_insert on dev_requests for insert to authenticated
  with check (is_dev() and created_by = auth.uid() and status = 'queued'
              and result is null and commit_url is null and started_at is null and finished_at is null);
create policy devreq_cancel on dev_requests for delete to authenticated
  using (is_dev() and created_by = auth.uid() and status = 'queued');
-- no update policy: clients can't change a request once it's submitted.

-- Abuse guard: at most 20 requests per person per 24 hours.
create or replace function trg_dev_requests_limit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from dev_requests
      where created_by = new.created_by and created_at > now() - interval '24 hours') >= 20 then
    raise exception 'You can submit up to 20 requests a day';
  end if;
  return new;
end $$;
drop trigger if exists dev_requests_limit on dev_requests;
create trigger dev_requests_limit before insert on dev_requests
  for each row execute function trg_dev_requests_limit();

-- Add a dev by handle (run as the project owner in the SQL editor, or as an admin from the app):
--   insert into dev_team (user_id) select id from profiles where handle = 'their_handle';
