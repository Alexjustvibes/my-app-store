-- Phase 8 — database side of the Build-38 client fixes. Applied live 2026-11-29 as migrations
-- phase8_ranked_leave_fixes + phase8_stop_auto_badges, plus the data fixes in 1b / 2b (run with the user's OK).
--   1. Ranked: an already-ended or deleted debate still closes its ranked match (no more "live forever" matches).
--   2. Badges: no more automatic catalog badges or their notifications; only admin-assigned badges remain.
--   3. Typing indicator: realtime.messages policies for private typing:<room> channels — verified, unchanged.
--   4. Nexus dot: reply / tag / everyone notifications carry entity.room_id — verified, unchanged.
-- Read-only checks used before/after: phase8-inspect.sql.

-- ───────────────────────── 1. Ranked / leave_debate ─────────────────────────
CREATE OR REPLACE FUNCTION public.leave_debate(d_id uuid)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare d debates; me uuid := auth.uid(); w uuid; ra integer; rb integer; ea double precision; sa double precision; delta integer := 0;
begin
  select * into d from debates where id = d_id for update;
  if not found then return; end if;
  if d.status = 'ended' then
    -- already over (timer ran out, votes, admin): still make sure the ranked match is closed
    if me is not null and (me in (d.creator_id, d.opponent_id) or is_admin()) then
      update ranked_matches set status = 'ended', ended_reason = coalesce(ended_reason, 'ended'), updated_at = now()
      where debate_id = d_id and status not in ('ended', 'cancelled');
    end if;
    return;
  end if;
  if me is null or (me is distinct from d.creator_id and me is distinct from d.opponent_id) then
    raise exception 'Only the debaters can leave this debate';
  end if;
  if d.opponent_id is null then
    update debates set status = 'ended', ended_at = now(), turn_holder = null, turn_ends_at = null where id = d_id;
    update ranked_matches set status = 'ended', ended_reason = 'left', updated_at = now()
      where debate_id = d_id and status not in ('ended', 'cancelled');
    return;
  end if;
  -- leaving forfeits: the other debater wins
  w := case when me = d.creator_id then d.opponent_id else d.creator_id end;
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
  update ranked_matches set status = 'ended', ended_reason = 'forfeit', updated_at = now() where debate_id = d_id;
  perform notify_user(w, 'debate_end', me, jsonb_build_object('room_id', d.room_id, 'debate_id', d.id, 'title', d.title, 'forfeit', true));
end $function$;

-- 1a. Root cause of the stuck match: its debate row was deleted and ranked_matches.debate_id is
--     ON DELETE SET NULL, so the match stayed 'live' with no debate and Leave had nothing to leave.
create or replace function public.trg_debate_delete_end_match() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update ranked_matches set status = 'ended', ended_reason = coalesce(ended_reason, 'debate_deleted'), updated_at = now()
  where debate_id = old.id and status not in ('ended', 'cancelled');
  return old;
end $$;
drop trigger if exists a_debate_delete_end_match on public.debates;
create trigger a_debate_delete_end_match before delete on public.debates
  for each row execute function public.trg_debate_delete_end_match();

-- ranked_state no longer hands back a 'live' match that has no debate
CREATE OR REPLACE FUNCTION public.ranked_state()
 RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'queued',    exists (select 1 from ranked_queue where user_id = auth.uid()),
    'joined_at', (select joined_at from ranked_queue where user_id = auth.uid()),
    'match',     (select to_jsonb(m) from ranked_matches m
                  where auth.uid() in (m.a, m.b) and m.status not in ('ended', 'cancelled')
                    and not (m.status = 'live' and m.debate_id is null)
                  order by m.created_at desc limit 1));
$function$;

-- 1b. one-off data fix: the stuck match (its5himself vs alexautodidact, debate deleted). No ELO change. 1 row.
update ranked_matches set status = 'ended', ended_reason = 'admin_cleanup', updated_at = now()
  where id = '78bb0146-0890-402a-adfc-11d63ec14dfd' and status = 'live';

-- ───────────────────────── 2. Badges ─────────────────────────
-- stop auto-awards (award_badges kept as a no-op so my_badge_progress() still works)
create or replace function public.award_badges(uid uuid, force boolean default false) returns int
language sql security definer set search_path = public as $$ select 0 $$;
revoke all on function public.award_badges(uuid, boolean) from public, anon, authenticated;

-- drops zz_badge_check on all 12 tables (messages, posts, post_comments, polls, post_likes, user_likes,
-- message_reactions, friendships, debate_votes, rooms, profiles, debates)
do $$ declare r record; begin
  for r in select tgrelid::regclass as t from pg_trigger where tgname = 'zz_badge_check' loop
    execute format('drop trigger if exists zz_badge_check on %s', r.t);
  end loop;
end $$;

-- no notifications for catalog badges (admin-assigned ones still notify)
create or replace function public.trg_notify_badge() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from badge_catalog c where c.label = new.label) then return new; end if;
  perform notify_user(new.user_id, 'badge', new.awarded_by,
    jsonb_build_object('label', new.label, 'title', new.label, 'icon', new.icon, 'color', new.color));
  return new;
end $$;

-- 2b. one-off data fix: existing catalog badges and their notifications (147 notifications, 148 badges, 54 users).
delete from notifications where type = 'badge' and coalesce(entity->>'label', entity->>'title') in (select label from badge_catalog);
delete from badges where label in (select label from badge_catalog);

-- ───────────────────────── 3. Typing channels (unchanged) ─────────────────────────
-- Verified live: mx_private_channels_read (SELECT) / mx_private_channels_write (INSERT) exist for authenticated
-- on topics like 'typing:%' or 'voice:%' (from phase2-features.sql). Room members can send and receive.

-- ───────────────────────── 4. Nexus dot (unchanged) ─────────────────────────
-- Verified live: trg_message_after sends 'reply' and 'tag', trg_notify_everyone sends 'everyone', all with
-- entity.room_id = new.room_id (a string uuid). Nexus = rooms.slug 'world' (917381a1-9467-4403-b657-0d1dc0f83b17).
-- The 3 'reply' rows without room_id are post-comment replies (phase5), which correctly don't light the dot.
