-- Phase 9: only the people in dev_approvers can accept or decline Dev Requests, and only they are
-- notified of new ones. Being a Maintrix admin is not enough (an admin could otherwise approve their
-- own requests). No client role can read or change the list; edit it from the SQL editor:
--   insert into dev_approvers (user_id) select id from profiles where handle = 'their_handle';
create table if not exists dev_approvers (user_id uuid primary key references profiles(id) on delete cascade);
alter table dev_approvers enable row level security;
revoke all on dev_approvers from anon, authenticated;
insert into dev_approvers (user_id) select id from profiles where handle = 'alexautodidact' on conflict do nothing;

create or replace function can_approve_dev_requests() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from dev_approvers where user_id = auth.uid());
$$;
revoke all on function can_approve_dev_requests() from public, anon;
grant execute on function can_approve_dev_requests() to authenticated;

create or replace function accept_dev_request(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r dev_requests; fired boolean;
begin
  if not can_approve_dev_requests() then raise exception 'Only the owner can accept requests'; end if;
  update dev_requests set status = 'queued', decided_by = auth.uid(), decided_at = now()
   where id = p_id and status = 'pending' returning * into r;
  if not found then raise exception 'That request is no longer waiting for approval'; end if;
  fired := fire_dev_routine('Accepted request: ' || r.title);
  return jsonb_build_object('fired', fired);
end $$;

create or replace function decline_dev_request(p_id uuid, p_reason text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not can_approve_dev_requests() then raise exception 'Only the owner can decline requests'; end if;
  update dev_requests set status = 'rejected', decided_by = auth.uid(), decided_at = now(), finished_at = now(),
         result = coalesce(nullif(btrim(left(p_reason, 500)), ''), 'Declined by the owner.')
   where id = p_id and status = 'pending';
  if not found then raise exception 'That request is no longer waiting for approval'; end if;
end $$;

create or replace function trg_dev_requests_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare who text; a record;
begin
  if tg_op = 'INSERT' then
    select coalesce('@' || handle, name, 'A dev') into who from profiles where id = new.created_by;
    for a in select user_id from dev_approvers where user_id is distinct from new.created_by loop
      perform notify_user(a.user_id, 'notice', null, jsonb_build_object(
        'text', who || ' requested a Maintrix change: “' || left(new.title, 80) || '”. Open Dev Requests to accept or decline it.',
        'preview', who || ' requested: ' || left(new.title, 80),
        'dev_request_id', new.id));
    end loop;
  elsif new.status is distinct from old.status and new.status in ('done', 'failed', 'rejected') then
    perform notify_user(new.created_by, 'notice', null, jsonb_build_object(
      'text', case new.status
                when 'done' then 'Your Dev Request “' || left(new.title, 80) || '” is live. ' || coalesce(left(new.result, 200), '')
                when 'failed' then 'Your Dev Request “' || left(new.title, 80) || '” couldn’t be completed. ' || coalesce(left(new.result, 200), '')
                else 'Your Dev Request “' || left(new.title, 80) || '” was declined. ' || coalesce(left(new.result, 200), '')
              end,
      'preview', 'Dev Request ' || case new.status when 'done' then 'shipped' when 'failed' then 'failed' else 'declined' end || ': ' || left(new.title, 80),
      'dev_request_id', new.id));
  end if;
  return null;
exception when others then
  return null;   -- never let a notification break the request itself
end $$;
