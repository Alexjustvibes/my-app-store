-- Phase 11 (2026-12-04): debate draws (Dev Request 53336dd1 from @its5himself) and the Dev Requests
-- routine retired.
--
--   * A debater can offer a draw; if the other debater accepts, the debate ends as a tie
--     (ranked: ELO moves as for a tie). Either side can cancel/decline a pending offer.
--   * Accepting a Dev Request no longer starts the Claude routine (the routine is disabled on claude.ai).
--     Accepted requests wait as 'queued' until the owner has Claude do them in a session.

alter table debates add column if not exists draw_offered_by uuid references profiles(id) on delete set null;
alter table debates add column if not exists draw_offered_at timestamptz;

create or replace function public._mx_end_tie(p_id uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
declare d debates; ra integer; rb integer; ea double precision; delta integer := 0;
begin
  select * into d from debates where id = p_id for update;
  if not found or d.status = 'ended' or d.opponent_id is null then return; end if;
  if d.ranked then
    select elo into ra from profiles where id = d.creator_id;
    select elo into rb from profiles where id = d.opponent_id;
    ea := 1.0 / (1.0 + power(10.0, (coalesce(rb, 1000) - coalesce(ra, 1000)) / 400.0));
    delta := round(32 * (0.5 - ea));
    update profiles set elo = elo + delta where id = d.creator_id;
    update profiles set elo = elo - delta where id = d.opponent_id;
  end if;
  update profiles set debate_ties = debate_ties + 1 where id in (d.creator_id, d.opponent_id);
  update debates set status = 'ended', ended_at = now(), winner_id = null,
    turn_holder = null, turn_ends_at = null, paused_at = null, paused_by = null, paused_left = null,
    draw_offered_by = null, draw_offered_at = null,
    elo_delta = case when d.ranked then abs(delta) end,
    elo_gain  = case when d.ranked then abs(delta) end,
    elo_loss  = case when d.ranked then abs(delta) end
  where id = p_id;
  update ranked_matches set status = 'ended', ended_reason = p_reason, updated_at = now() where debate_id = p_id;
  perform notify_user(d.creator_id,  'debate_end', auth.uid(), jsonb_build_object('room_id', d.room_id, 'debate_id', d.id, 'title', d.title, 'draw', true));
  perform notify_user(d.opponent_id, 'debate_end', auth.uid(), jsonb_build_object('room_id', d.room_id, 'debate_id', d.id, 'title', d.title, 'draw', true));
end $$;
revoke all on function public._mx_end_tie(uuid, text) from public, anon, authenticated;

create or replace function public.debate_offer_draw(p_debate uuid) returns void
language plpgsql security definer set search_path = public as $$
declare d debates; me uuid := auth.uid(); other uuid; who text;
begin
  select * into d from debates where id = p_debate for update;
  if not found or d.status <> 'active' or d.opponent_id is null then raise exception 'This debate isn’t live'; end if;
  if me is null or (me is distinct from d.creator_id and me is distinct from d.opponent_id) then
    raise exception 'Only the debaters can offer a draw';
  end if;
  if d.draw_offered_by is not null and d.draw_offered_by <> me then
    raise exception 'Your opponent already offered a draw — accept or decline it';
  end if;
  update debates set draw_offered_by = me, draw_offered_at = now() where id = p_debate;
  other := case when me = d.creator_id then d.opponent_id else d.creator_id end;
  select coalesce('@' || handle, name, 'Your opponent') into who from profiles where id = me;
  perform notify_user(other, 'notice', me, jsonb_build_object(
    'text', who || ' offered a draw in “' || left(d.title, 80) || '”. Open the debate to accept or decline.',
    'preview', who || ' offered a draw',
    'room_id', d.room_id, 'debate_id', d.id));
end $$;
revoke all on function public.debate_offer_draw(uuid) from public, anon;
grant execute on function public.debate_offer_draw(uuid) to authenticated;

create or replace function public.debate_respond_draw(p_debate uuid, p_accept boolean) returns void
language plpgsql security definer set search_path = public as $$
declare d debates; me uuid := auth.uid(); who text;
begin
  select * into d from debates where id = p_debate for update;
  if not found or d.status <> 'active' then raise exception 'This debate isn’t live'; end if;
  if me is null or (me is distinct from d.creator_id and me is distinct from d.opponent_id) then
    raise exception 'Only the debaters can answer a draw offer';
  end if;
  if d.draw_offered_by is null then raise exception 'There’s no draw offer right now'; end if;
  if coalesce(p_accept, false) then
    if d.draw_offered_by = me then raise exception 'Waiting for your opponent to accept'; end if;
    perform _mx_end_tie(p_debate, 'draw');
  else
    update debates set draw_offered_by = null, draw_offered_at = null where id = p_debate;
    if d.draw_offered_by <> me then
      select coalesce('@' || handle, name, 'Your opponent') into who from profiles where id = me;
      perform notify_user(d.draw_offered_by, 'notice', me, jsonb_build_object(
        'text', who || ' declined your draw offer in “' || left(d.title, 80) || '”.',
        'preview', who || ' declined the draw',
        'room_id', d.room_id, 'debate_id', d.id));
    end if;
  end if;
end $$;
revoke all on function public.debate_respond_draw(uuid, boolean) from public, anon;
grant execute on function public.debate_respond_draw(uuid, boolean) to authenticated;

-- Dev Requests: accepting just queues it; nothing is started automatically any more.
create or replace function public.accept_dev_request(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r dev_requests;
begin
  if not can_approve_dev_requests() then raise exception 'Only the owner can accept requests'; end if;
  update dev_requests set status = 'queued', decided_by = auth.uid(), decided_at = now()
   where id = p_id and status = 'pending' returning * into r;
  if not found then raise exception 'That request is no longer waiting for approval'; end if;
  return jsonb_build_object('queued', true);
end $$;
revoke all on function public.accept_dev_request(uuid) from public, anon;
grant execute on function public.accept_dev_request(uuid) to authenticated;
