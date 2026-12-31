-- =====================================================================
-- ADDENDUM 21 — MATCH chat list: last-message time + preview
-- (2026-12-31, client v92)
-- Owner request: many chats get crowded — show compact rectangles
-- titled by the request title, tap to open the chat, newest
-- conversation first.
-- The client (v92) already does this with the data on_match_my
-- returns today (match created_at + notifications + loaded
-- messages). This addendum makes "newest first" exact even when
-- the notification list is pruned: on_match_my also returns
--   last_message_at    — created_at of the newest message
--   last_message_body  — its text (chat preview line)
--   updated_at         — match row update time
-- Only participants receive a match row (existing WHERE clause),
-- so the preview never leaves the two sides of the conversation.
-- Identical to ADDENDUM 20's on_match_my otherwise (snapshot
-- labels kept). Run ONCE in the Supabase SQL Editor (owner
-- approval). Safe to re-run. NOT deployed by the client build;
-- the client works before and after it runs.
-- =====================================================================
begin;

create or replace function public.on_match_my()
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid();
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  return jsonb_build_object(
    'profiles', coalesce((select jsonb_agg(to_jsonb(p) order by p.kind)
      from public.on_match_profiles p where p.user_id = v_uid), '[]'::jsonb),
    'posts', coalesce((select jsonb_agg(to_jsonb(p) order by p.created_at desc)
      from public.on_match_posts p where p.user_id = v_uid), '[]'::jsonb),
    'matches', coalesce((select jsonb_agg(jsonb_build_object(
        'id', m.id, 'post_id', m.post_id, 'profile_id', m.profile_id,
        'score', m.score, 'reasons', m.reasons, 'status', m.status,
        'role', case when m.post_owner = v_uid then 'post' else 'profile' end,
        'my_decision', case when m.post_owner = v_uid
          then m.post_owner_decision else m.profile_owner_decision end,
        'other_decision', case when m.post_owner = v_uid
          then m.profile_owner_decision else m.post_owner_decision end,
        'post_kind', po.kind,
        'post_title', coalesce(m.post_title_snap, po.title),
        'profile_title', coalesce(m.profile_title_snap, pr.title),
        'profession', case when m.post_owner = v_uid
          then coalesce(m.profile_profession, pr.profession)
          else coalesce(m.post_profession, po.profession) end,
        'skills', case when m.post_owner = v_uid
          then to_jsonb(pr.skills) else to_jsonb(po.skills) end,
        'area', case when m.post_owner = v_uid then pr.area else po.area end,
        'work_mode', case when m.post_owner = v_uid
          then pr.work_mode else po.work_mode end,
        'salary_text', po.salary_text, 'conditions',
          case when m.post_owner = v_uid then pr.conditions else po.conditions end,
        'experience_years', pr.experience_years, 'education', pr.education,
        'availability', pr.availability, 'created_at', m.created_at,
        'updated_at', m.updated_at,
        'last_message_at', lm.created_at,
        'last_message_body', lm.body)
        order by m.score desc)
      from public.on_match_matches m
      join public.on_match_posts po on po.id = m.post_id
      join public.on_match_profiles pr on pr.id = m.profile_id
      left join lateral (
        select msg.created_at, msg.body
        from public.on_match_messages msg
        where msg.match_id = m.id
        order by msg.created_at desc
        limit 1) lm on true
      where m.post_owner = v_uid or m.profile_owner = v_uid), '[]'::jsonb),
    'notifications', coalesce((select jsonb_agg(to_jsonb(n)
        order by n.created_at desc)
      from (select * from public.on_match_notifications
             where user_id = v_uid order by created_at desc limit 30) n),
      '[]'::jsonb));
end $$;

commit;

-- Verify (read-only, as a signed-in participant via the app):
-- open MATCH > ההודעות שלי — chats are rectangles, newest first,
-- each showing its last message preview and time.
