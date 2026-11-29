-- Phase 8: Dev Requests need an admin's approval, and everyone hears about it.
--
--   * New requests start as 'pending' (waiting for approval) instead of 'queued'.
--   * Admins get a Maintrix notification for every new request.
--   * An admin accepts (pending -> queued, and the Claude routine is started right away through its
--     API trigger) or declines (pending -> rejected, with a reason).
--   * When a request finishes (done / failed / rejected) the requester gets a notification.
--
-- The routine's fire token lives in Supabase Vault as 'routine_fire_token'. It is created by the
-- project owner on claude.ai (routine -> Edit -> Trigger -> API) and stored with:
--   select vault.create_secret('<token>', 'routine_fire_token');
-- Without it, accepted requests stay queued until the routine runs by other means.

alter table dev_requests drop constraint if exists dev_requests_status_check;
alter table dev_requests add constraint dev_requests_status_check
  check (status in ('pending', 'queued', 'working', 'done', 'failed', 'rejected'));
alter table dev_requests alter column status set default 'pending';
alter table dev_requests add column if not exists decided_by uuid references profiles(id) on delete set null;
alter table dev_requests add column if not exists decided_at timestamptz;

drop policy if exists devreq_insert on dev_requests;
drop policy if exists devreq_cancel on dev_requests;
create policy devreq_insert on dev_requests for insert to authenticated
  with check (is_dev() and created_by = auth.uid() and status = 'pending'
              and result is null and commit_url is null and started_at is null and finished_at is null
              and decided_by is null and decided_at is null);
create policy devreq_cancel on dev_requests for delete to authenticated
  using (is_dev() and created_by = auth.uid() and status in ('pending', 'queued'));

-- Start the routine now (best effort; returns whether a request was sent).
create or replace function fire_dev_routine(p_note text default null) returns boolean
language plpgsql security definer set search_path = public as $$
declare tok text;
begin
  select decrypted_secret into tok from vault.decrypted_secrets where name = 'routine_fire_token' limit 1;
  if tok is null then return false; end if;
  perform net.http_post(
    url := 'https://api.anthropic.com/v1/claude_code/routines/trig_01UDnSis3fUwgQLdXheg1BgU/fire',
    body := jsonb_build_object('text', coalesce(p_note, 'An admin accepted a Dev Request.')),
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || tok,
      'anthropic-beta', 'experimental-cc-routine-2026-04-01',
      'anthropic-version', '2023-06-01',
      'Content-Type', 'application/json'),
    timeout_milliseconds := 10000);
  return true;
exception when others then
  return false;
end $$;
revoke all on function fire_dev_routine(text) from public, anon, authenticated;

create or replace function accept_dev_request(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r dev_requests; fired boolean;
begin
  if not coalesce(is_admin(), false) then raise exception 'Only admins can accept requests'; end if;
  update dev_requests set status = 'queued', decided_by = auth.uid(), decided_at = now()
   where id = p_id and status = 'pending' returning * into r;
  if not found then raise exception 'That request is no longer waiting for approval'; end if;
  fired := fire_dev_routine('Accepted request: ' || r.title);
  return jsonb_build_object('fired', fired);
end $$;
revoke all on function accept_dev_request(uuid) from public, anon;
grant execute on function accept_dev_request(uuid) to authenticated;

create or replace function decline_dev_request(p_id uuid, p_reason text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(is_admin(), false) then raise exception 'Only admins can decline requests'; end if;
  update dev_requests set status = 'rejected', decided_by = auth.uid(), decided_at = now(), finished_at = now(),
         result = coalesce(nullif(btrim(left(p_reason, 500)), ''), 'Declined by an admin.')
   where id = p_id and status = 'pending';
  if not found then raise exception 'That request is no longer waiting for approval'; end if;
end $$;
revoke all on function decline_dev_request(uuid, text) from public, anon;
grant execute on function decline_dev_request(uuid, text) to authenticated;

-- Notifications (Maintrix shows type 'notice' as "Maintrix team <text>", with push).
create or replace function trg_dev_requests_notify() returns trigger
language plpgsql security definer set search_path = public as $$
declare who text; a record;
begin
  if tg_op = 'INSERT' then
    select coalesce('@' || handle, name, 'A dev') into who from profiles where id = new.created_by;
    for a in select id from profiles where is_admin and id is distinct from new.created_by loop
      perform notify_user(a.id, 'notice', null, jsonb_build_object(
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
drop trigger if exists dev_requests_notify on dev_requests;
create trigger dev_requests_notify after insert or update of status on dev_requests
  for each row execute function trg_dev_requests_notify();
