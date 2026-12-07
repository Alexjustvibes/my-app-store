-- Phase 12 (2026-12-07): Dev Request 20d2b546 from @its5himself.
--
--   * ranked_state() also returns who is waiting in the ranked queue ('queue': user ids, oldest first,
--     not including you) and 'waiting' (everyone in the queue, you included), for the "In queue:" row.
--   * debate_done_talking() takes p_podium: when both debaters are in the debate call (podium), a debater
--     can end their turn without typing. Podium presence is realtime-only (the server can't see it), so the
--     client reports it.

create or replace function public.ranked_state() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'queued',    exists (select 1 from ranked_queue where user_id = auth.uid()),
    'joined_at', (select joined_at from ranked_queue where user_id = auth.uid()),
    'live',      _mx_active_debates(auth.uid()),
    'waiting',   (select count(*) from ranked_queue),
    'queue',     coalesce((select jsonb_agg(q.user_id order by q.joined_at)
                           from (select user_id, joined_at from ranked_queue
                                 where user_id is distinct from auth.uid()
                                 order by joined_at limit 20) q), '[]'::jsonb),
    'match',     (select to_jsonb(m) from ranked_matches m
                  where auth.uid() in (m.a, m.b) and m.status in ('coinflip', 'topic', 'review')
                  order by m.created_at desc limit 1));
$$;

drop function if exists public.debate_done_talking(uuid);
create or replace function public.debate_done_talking(p_debate uuid, p_podium boolean default false) returns void
language plpgsql security definer set search_path = public as $$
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
     and not coalesce(p_podium, false)
     and not exists (select 1 from messages m
                     where m.room_id = d.room_id and m.author_id = me and not coalesce(m.is_system, false)
                       and d.paused_at is null and d.turn_started_at is not null and m.created_at >= d.turn_started_at
                       and (btrim(coalesce(m.body, '')) <> '' or m.media_path is not null)) then
    raise exception 'Type something before you end your turn';
  end if;
  perform _debate_next_turn(p_debate);
end $$;
revoke all on function public.debate_done_talking(uuid, boolean) from public, anon;
grant execute on function public.debate_done_talking(uuid, boolean) to authenticated;
