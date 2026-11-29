-- Phase 8 section 0 as ONE read-only query (the Supabase SQL editor shows only the last result).
-- Paste all of it, run, and copy the single cell it returns.
select jsonb_pretty(jsonb_build_object(
  'stuck_matches', (select coalesce(jsonb_agg(x), '[]') from (
      select m.id as match_id, m.status as match_status, m.a, m.b, m.updated_at,
             d.id as debate_id, d.status as debate_status, d.started_at, d.ended_at,
             d.turn_no, d.rounds, d.turn_holder, d.paused_at
      from ranked_matches m left join debates d on d.id = m.debate_id
      where m.status = 'live' and (d.id is null or d.status = 'ended' or d.started_at < now() - interval '1 day')
      order by m.updated_at desc) x),
  'active_debates_over_1_day', (select coalesce(jsonb_agg(x), '[]') from (
      select id, ranked, creator_id, opponent_id, started_at, turn_no, rounds, turn_holder, paused_at
      from debates where status = 'active' and started_at < now() - interval '1 day') x),
  'leave_debate_returns_early_when_ended',
      (select pg_get_functiondef('public.leave_debate(uuid)'::regprocedure) like '%d.status = ''ended'' then return;%'),
  'badge_triggers', (select coalesce(jsonb_agg(jsonb_build_object('table', tgrelid::regclass::text, 'trigger', tgname, 'enabled', tgenabled)), '[]')
      from pg_trigger where tgname in ('zz_badge_check', 'notify_badge')),
  'catalog_badge_rows', (select count(*) from badges where label in (select label from badge_catalog)),
  'catalog_badge_users', (select count(distinct user_id) from badges where label in (select label from badge_catalog)),
  'admin_badges_kept', (select coalesce(jsonb_object_agg(label, n), '{}') from (
      select label, count(*) n from badges where label not in (select label from badge_catalog) group by label) x),
  'realtime_policies', (select coalesce(jsonb_agg(jsonb_build_object('name', policyname, 'cmd', cmd, 'roles', roles, 'using', qual, 'check', with_check)), '[]')
      from pg_policies where schemaname = 'realtime' and tablename = 'messages'),
  'message_triggers', (select coalesce(jsonb_agg(jsonb_build_object('trigger', tgname, 'function', tgfoid::regproc::text, 'enabled', tgenabled)), '[]')
      from pg_trigger where tgrelid = 'public.messages'::regclass and not tgisinternal),
  'recent_mention_notifs', (select coalesce(jsonb_agg(x), '[]') from (
      select type, kind, entity ? 'room_id' as has_room_id, count(*) n from notifications
      where type in ('reply', 'tag', 'everyone') and created_at > now() - interval '30 days' group by 1, 2, 3) x),
  'nexus_room', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'slug', slug)), '[]') from rooms where slug = 'world')
)) as result;
