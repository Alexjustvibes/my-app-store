-- Phase 10: debate rules from @its5himself's Dev Request 2bed157f (done by hand, 2026-12-04).
--
--   * Spectator chat is its own room. Before this, a debate's chat_room_id was the debate room itself,
--     so spectators' chat showed up in the debate and debaters' turns showed up in the spectator chat.
--     Spectators can't post in the debate room; debaters can't post in the spectator chat.
--   * Debaters can't vote in their own debate; votes must be for one of the two debaters.
--   * When all turns are done the debate ends by itself, but only once the votes pick a winner
--     (at least one vote and no tie). Debaters can't end it early without a winner; admins still can.
--   * "Done talking" needs something typed during your turn.
--   * Debate messages can only be edited during your own running turn, and only the ones from that turn.
--   * Nobody moves for 24 hours on their turn -> the debate ends and they lose (pg_cron, every 10 min).
--     The same sweep also passes turns whose clock ran out while nobody had the debate open.
--   * Up to 3 debates at once: you can queue for ranked again while in live debates.

create extension if not exists pg_cron;

-- ---------------------------------------------------------------- spectator chat rooms
create or replace function public._mx_make_debate_chat() returns trigger
language plpgsql security definer set search_path = public as $$
declare r uuid;
begin
  if new.room_id is not null and (new.chat_room_id is null or new.chat_room_id = new.room_id) then
    insert into rooms (kind, title, is_public, owner_id)
    values ('debate_chat', 'Spectator chat · ' || left(coalesce(new.title, 'Debate'), 100), true, new.creator_id)
    returning id into r;
    new.chat_room_id := r;
  end if;
  return new;
end $$;
drop trigger if exists a_mx_debate_chat on public.debates;
create trigger a_mx_debate_chat before insert or update of room_id, chat_room_id on public.debates
  for each row execute function public._mx_make_debate_chat();

-- existing debates get their own spectator room; spectators' old messages move there
do $$
declare r record;
begin
  for r in select id from debates where room_id is not null and (chat_room_id is null or chat_room_id = room_id) loop
    update debates set chat_room_id = null where id = r.id;   -- the trigger fills in a new room
  end loop;
  update messages m set room_id = d.chat_room_id
  from debates d
  where m.room_id = d.room_id and d.chat_room_id is distinct from d.room_id
    and not coalesce(m.is_system, false)
    and m.author_id is distinct from d.creator_id and m.author_id is distinct from d.opponent_id;
end $$;

-- who may post where
CREATE OR REPLACE FUNCTION public.guard_debate_message()
 RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare d record;
begin
  if coalesce(new.is_system, false) then return new; end if;
  -- spectator chat: debaters can read along but not post
  select id, creator_id, opponent_id into d from debates
   where chat_room_id = new.room_id and chat_room_id is distinct from room_id limit 1;
  if d.id is not null then
    if new.author_id = d.creator_id or new.author_id = d.opponent_id then
      raise exception 'debater_spectator_chat';
    end if;
    return new;
  end if;
  select id, creator_id, opponent_id, turn_holder, paused_at, stage_guest, status into d
  from debates where room_id = new.room_id order by (status = 'active') desc limit 1;
  if d.id is null then return new; end if;
  if new.author_id is distinct from d.creator_id and new.author_id is distinct from d.opponent_id then
    -- a spectator the debaters brought on stage speaks on their stage turn
    if d.status = 'active' and d.stage_guest is not null and d.stage_guest = new.author_id and d.turn_holder = new.author_id then
      return new;
    end if;
    raise exception 'spectator_debate_room';
  end if;
  if d.status <> 'active' then return new; end if;
  if d.paused_at is not null then
    raise exception 'not_ready';
  end if;
  if d.turn_holder is not null and d.turn_holder is distinct from new.author_id then
    raise exception 'not_your_turn';
  end if;
  return new;
end $function$;

-- ---------------------------------------------------------------- editing
create or replace function public._mx_guard_debate_edit() returns trigger
language plpgsql security definer set search_path = public as $$
declare d record;
begin
  if new.body is not distinct from old.body or coalesce(old.is_system, false) then return new; end if;
  select id, creator_id, opponent_id, turn_holder, paused_at, turn_started_at, status into d
  from debates where room_id = old.room_id
    and (old.author_id = creator_id or old.author_id = opponent_id)
  order by (status = 'active') desc limit 1;
  if d.id is null then return new; end if;
  if d.status = 'active' and d.turn_holder = old.author_id and d.paused_at is null
     and d.turn_started_at is not null and old.created_at >= d.turn_started_at then
    return new;
  end if;
  raise exception 'debate_edit_locked';
end $$;
drop trigger if exists b_mx_guard_debate_edit on public.messages;
create trigger b_mx_guard_debate_edit before update of body on public.messages
  for each row execute function public._mx_guard_debate_edit();

-- ---------------------------------------------------------------- votes and ending
create or replace function public._mx_vote_leader(p_id uuid) returns uuid
language sql stable security definer set search_path = public as $$
  select case when vc > vo then d.creator_id when vo > vc then d.opponent_id end
  from debates d,
  lateral (select count(*) filter (where v.vote_for = d.creator_id) vc,
                  count(*) filter (where v.vote_for = d.opponent_id) vo
           from debate_votes v where v.debate_id = d.id) t
  where d.id = p_id and d.opponent_id is not null;
$$;

-- ends the debate if every turn is done and the votes have a winner (returns whether it ended)
create or replace function public._mx_try_finish_debate(p_id uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare d debates;
begin
  select * into d from debates where id = p_id;
  if not found or d.status <> 'active' or d.opponent_id is null or d.turn_holder is not null
     or d.stage_guest is not null or coalesce(d.turn_secs, 0) = 0
     or coalesce(d.turn_no, 0) <= greatest(d.rounds, 1) * 2 then
    return false;
  end if;
  if _mx_vote_leader(p_id) is null then return false; end if;
  perform _end_debate(p_id);
  return true;
end $$;
revoke all on function public._mx_try_finish_debate(uuid) from public, anon, authenticated;

create or replace function public._mx_guard_vote() returns trigger
language plpgsql security definer set search_path = public as $$
declare d record;
begin
  select status, creator_id, opponent_id into d from debates where id = new.debate_id;
  if d.status is distinct from 'active' then raise exception 'Voting is closed for this debate'; end if;
  if new.voter_id = d.creator_id or new.voter_id = d.opponent_id then
    raise exception 'Debaters can’t vote in their own debate';
  end if;
  if new.vote_for is distinct from d.creator_id and new.vote_for is distinct from d.opponent_id then
    raise exception 'Vote for one of the debaters';
  end if;
  return new;
end $$;
drop trigger if exists b_mx_guard_vote on public.debate_votes;
create trigger b_mx_guard_vote before insert or update on public.debate_votes
  for each row execute function public._mx_guard_vote();

create or replace function public._mx_after_vote() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform _mx_try_finish_debate(new.debate_id);
  return null;
end $$;
drop trigger if exists mx_after_vote on public.debate_votes;
create trigger mx_after_vote after insert or update on public.debate_votes
  for each row execute function public._mx_after_vote();

CREATE OR REPLACE FUNCTION public._debate_next_turn(p_id uuid)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare d debates; nxt uuid; total integer; t integer;
begin
  select * into d from debates where id = p_id for update;
  if not found or d.status <> 'active' then return; end if;
  t := nullif(d.turn_secs, 0);
  if d.stage_guest is not null then
    update debates set turn_holder = d.stage_return, stage_guest = null, stage_return = null,
      turn_started_at = null, turn_ends_at = null,
      paused_at = now(), paused_by = null, paused_left = t
    where id = p_id;
    return;
  end if;
  total := greatest(d.rounds, 1) * 2;
  if d.turn_no >= total then
    update debates set turn_holder = null, turn_started_at = null, turn_ends_at = null, turn_no = total + 1,
      paused_at = null, paused_by = null, paused_left = null
    where id = p_id;
    perform _mx_try_finish_debate(p_id);   -- ends now if the votes already have a winner
    return;
  end if;
  nxt := case when d.turn_holder = d.creator_id then d.opponent_id else d.creator_id end;
  update debates set turn_no = d.turn_no + 1, turn_holder = nxt,
    turn_started_at = null, turn_ends_at = null,
    paused_at = now(), paused_by = null, paused_left = t
  where id = p_id;
end $function$;

CREATE OR REPLACE FUNCTION public.end_debate(d_id uuid)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare d debates;
begin
  select * into d from debates where id = d_id;
  if not found then raise exception 'Debate not found'; end if;
  if not (auth.uid() in (d.creator_id, d.opponent_id) or is_admin()) then raise exception 'Only the debaters can end this'; end if;
  if not is_admin() and d.opponent_id is not null and _mx_vote_leader(d_id) is null then
    raise exception 'The debate can’t end until the votes pick a winner';
  end if;
  perform _end_debate(d_id);
end $function$;

CREATE OR REPLACE FUNCTION public.vote_end_debate(d_id uuid)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare d debates; n integer;
begin
  insert into debate_end_votes (debate_id, voter_id) values (d_id, auth.uid()) on conflict do nothing;
  select * into d from debates where id = d_id;
  if d.status = 'active' and d.opponent_id is not null and auth.uid() in (d.creator_id, d.opponent_id) then
    select count(*) into n from debate_end_votes where debate_id = d_id and voter_id in (d.creator_id, d.opponent_id);
    if n >= 2 and _mx_vote_leader(d_id) is not null then perform _end_debate(d_id); end if;
  end if;
end $function$;

-- ---------------------------------------------------------------- done talking needs typing
CREATE OR REPLACE FUNCTION public.debate_done_talking(p_debate uuid)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare d debates; me uuid := auth.uid();
begin
  select * into d from debates where id = p_debate;
  if not found or d.status <> 'active' then return; end if;
  if me is distinct from d.turn_holder
     and not (me in (d.creator_id, d.opponent_id) and d.stage_guest is not null)
     and not is_admin() then
    raise exception 'It''s not your turn';
  end if;
  if me = d.turn_holder and d.stage_guest is null and coalesce(d.turn_secs, 0) > 0
     and not exists (select 1 from messages m
                     where m.room_id = d.room_id and m.author_id = me and not coalesce(m.is_system, false)
                       and d.paused_at is null and d.turn_started_at is not null and m.created_at >= d.turn_started_at
                       and (btrim(coalesce(m.body, '')) <> '' or m.media_path is not null)) then
    raise exception 'Type something before you end your turn';
  end if;
  perform _debate_next_turn(p_debate);
end $function$;

-- ---------------------------------------------------------------- 24 hours idle = loss
create or replace function public._mx_forfeit_debate(d_id uuid, p_loser uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
declare d debates; w uuid; ra integer; rb integer; ea double precision; sa double precision; delta integer := 0;
begin
  select * into d from debates where id = d_id for update;
  if not found or d.status <> 'active' or d.opponent_id is null then return; end if;
  if p_loser is distinct from d.creator_id and p_loser is distinct from d.opponent_id then return; end if;
  w := case when p_loser = d.creator_id then d.opponent_id else d.creator_id end;
  if d.ranked then
    select elo into ra from profiles where id = d.creator_id;
    select elo into rb from profiles where id = d.opponent_id;
    ea := 1.0 / (1.0 + power(10.0, (coalesce(rb, 1000) - coalesce(ra, 1000)) / 400.0));
    sa := case when w = d.creator_id then 1.0 else 0.0 end;
    delta := round(32 * (sa - ea));
    update profiles set elo = elo + delta where id = d.creator_id;
    update profiles set elo = elo - delta where id = d.opponent_id;
  end if;
  update profiles set
    debate_wins   = debate_wins   + case when id = w then 1 else 0 end,
    debate_losses = debate_losses + case when id <> w then 1 else 0 end
  where id in (d.creator_id, d.opponent_id);
  update debates set status = 'ended', ended_at = now(), winner_id = w,
    turn_holder = null, turn_ends_at = null, paused_at = null, paused_by = null, paused_left = null,
    elo_delta = case when d.ranked then abs(delta) end,
    elo_gain  = case when d.ranked then abs(delta) end,
    elo_loss  = case when d.ranked then abs(delta) end
  where id = d_id;
  update ranked_matches set status = 'ended', ended_reason = p_reason, updated_at = now() where debate_id = d_id;
  perform notify_user(w, 'debate_end', p_loser, jsonb_build_object('room_id', d.room_id, 'debate_id', d.id, 'title', d.title, 'forfeit', true, 'reason', p_reason));
  perform notify_user(p_loser, 'debate_end', w, jsonb_build_object('room_id', d.room_id, 'debate_id', d.id, 'title', d.title, 'reason', p_reason));
end $$;
revoke all on function public._mx_forfeit_debate(uuid, uuid, text) from public, anon, authenticated;

create or replace function public._mx_debate_idle_sweep() returns integer
language plpgsql security definer set search_path = public as $$
declare d debates; last_move timestamptz; n integer := 0;
begin
  -- turns whose clock ran out while nobody had the debate open pass to the other side
  for d in select * from debates where status = 'active' and opponent_id is not null and paused_at is null
             and turn_holder is not null and turn_ends_at is not null and turn_ends_at < now() - interval '10 seconds' loop
    perform _debate_next_turn(d.id);
  end loop;
  -- whoever has the turn and hasn't moved for 24 hours loses
  for d in select * from debates where status = 'active' and opponent_id is not null and coalesce(turn_secs, 0) > 0
             and stage_guest is null and turn_holder is not null and turn_holder in (creator_id, opponent_id) loop
    select greatest(coalesce(d.paused_at, '-infinity'), coalesce(d.turn_started_at, '-infinity'), coalesce(d.started_at, '-infinity'),
                    coalesce((select max(m.created_at) from messages m where m.room_id = d.room_id and m.author_id = d.turn_holder), '-infinity'))
      into last_move;
    if last_move < now() - interval '24 hours' then
      perform _mx_forfeit_debate(d.id, d.turn_holder, 'idle');
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;
revoke all on function public._mx_debate_idle_sweep() from public, anon, authenticated;

select cron.unschedule(jobid) from cron.job where jobname = 'mx-debate-idle';
select cron.schedule('mx-debate-idle', '*/10 * * * *', 'select public._mx_debate_idle_sweep()');

-- ---------------------------------------------------------------- up to 3 debates at once
create or replace function public._mx_active_debates(p_uid uuid) returns integer
language sql stable security definer set search_path = public as $$
  select count(*)::int from debates where status = 'active' and p_uid in (creator_id, opponent_id);
$$;

CREATE OR REPLACE FUNCTION public.ranked_join()
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare me uuid := auth.uid(); opp uuid; mid uuid; qref uuid := '00000000-0000-0000-0000-00000000a001';
begin
  if me is null then raise exception 'Sign in first'; end if;
  -- a match still being set up (coin flip, topic, review) comes first
  if exists (select 1 from ranked_matches where me in (a, b)
             and (status in ('coinflip', 'topic', 'review') or (status = 'live' and debate_id is null))) then
    return ranked_state();
  end if;
  if _mx_active_debates(me) >= 3 then
    raise exception 'You’re already in 3 debates — finish one before queuing again';
  end if;
  select q.user_id into opp from ranked_queue q
   where q.user_id <> me
     and not exists (select 1 from ranked_matches m where q.user_id in (m.a, m.b) and m.status in ('coinflip', 'topic', 'review'))
     and _mx_active_debates(q.user_id) < 3
   order by q.joined_at limit 1 for update skip locked;
  if opp is null then
    insert into ranked_queue (user_id) values (me) on conflict do nothing;
    if _notify_once(qref, me, 'rq_join', qref) then
      insert into notifications (user_id, type, kind, actor_id, entity, body)
      select p.id, 'ranked_queue', 'ranked_queue', me, '{}'::jsonb, 'Looking for a ranked debate'
      from profiles p
      where p.id <> me and p.handle is not null and not coalesce(p.banned, false)
        and coalesce(p.notif_prefs -> 'debate_live', 'true'::jsonb) <> 'false'::jsonb
        and not exists (select 1 from ranked_matches m where p.id in (m.a, m.b) and m.status in ('coinflip', 'topic', 'review'))
        and _mx_active_debates(p.id) < 3;
    end if;
  else
    delete from ranked_queue where user_id in (me, opp);
    insert into ranked_matches (a, b, status) values (opp, me, 'coinflip') returning id into mid;
    perform notify_user(opp, 'ranked_match', me, jsonb_build_object('match_id', mid));
  end if;
  return ranked_state();
end $function$;

-- 'match' is the one being set up; live ones are reached from the Debates list ('live' counts them)
CREATE OR REPLACE FUNCTION public.ranked_state()
 RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'queued',    exists (select 1 from ranked_queue where user_id = auth.uid()),
    'joined_at', (select joined_at from ranked_queue where user_id = auth.uid()),
    'live',      _mx_active_debates(auth.uid()),
    'match',     (select to_jsonb(m) from ranked_matches m
                  where auth.uid() in (m.a, m.b) and m.status in ('coinflip', 'topic', 'review')
                  order by m.created_at desc limit 1));
$function$;

CREATE OR REPLACE FUNCTION public.join_debate(d_id uuid)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare d debates; t integer;
begin
  select * into d from debates where id = d_id for update;
  if not found then raise exception 'Debate not found'; end if;
  if d.status <> 'open' then raise exception 'This debate has already started'; end if;
  if d.creator_id = auth.uid() then raise exception 'You can''t debate yourself'; end if;
  if _mx_active_debates(auth.uid()) >= 3 then raise exception 'You’re already in 3 debates — finish one first'; end if;
  t := nullif(d.turn_secs, 0);
  update debates set
    opponent_id = auth.uid(), status = 'active', started_at = now(),
    turn_no = 1, turn_holder = d.creator_id, turn_started_at = now(),
    turn_ends_at = case when t is null then null else now() + make_interval(secs => t) end,
    ends_at = case when coalesce(d.round_secs, 0) > 0
                   then now() + make_interval(secs => d.round_secs * greatest(d.rounds, 1)) end
  where id = d_id;
  if d.room_id is not null then
    insert into room_members (room_id, user_id, rank) values (d.room_id, auth.uid(), 'Initiate') on conflict do nothing;
  end if;
  perform notify_user(d.creator_id, 'debate_join', auth.uid(), jsonb_build_object('room_id', d.room_id, 'title', d.title));
end $function$;
