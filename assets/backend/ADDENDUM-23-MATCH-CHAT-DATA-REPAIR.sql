-- =====================================================================
-- ADDENDUM 23 — MATCH data repair: un-mix the חשמלאי / נהג chat
-- (2026-12-31, client v94)
-- Owner report (screenshot 17:36): the chat titled
-- "שיחה פרטית · נהג" shows the old חשמלאי messages (13:28–13:32).
-- Root cause: ADDENDUM 20 backfilled the pre-existing match row
-- with the THEN-CURRENT profile (נהג), so the old חשמלאי
-- conversation kept its messages but received the נהג label. The
-- חשמלאי match created afterwards is a separate, empty row.
-- Client and server already isolate chats by match id (v91); the
-- DATA is mislabeled, so this repairs the existing data:
--   * messages written BEFORE the חשמלאי match existed move from
--     the נהג-labeled match to the חשמלאי match (same post+profile
--     pair) — the old חשמלאי history stays only under חשמלאי;
--   * their new_message notifications move with them, so unread
--     counts and previews follow the messages;
--   * the נהג match stays as its own clean, separate chat. Any
--     genuinely new נהג messages (written after the חשמלאי match
--     was created) are NOT touched.
-- Guards: aborts with rollback (nothing changed) if more than one
-- pair matches this exact signature, or if the חשמלאי chat is not
-- open (accepted by both sides). If no pair matches, it does
-- nothing and says so. Safe to re-run: after the repair no message
-- matches the move rule, so a second run moves 0 rows.
-- Run ONCE in the Supabase SQL Editor (owner approval). NOT
-- deployed by the client build. The final SELECT prints message
-- counts per label — חשמלאי must hold the old messages, נהג 0.
--
-- Optional diagnostic BEFORE running (read-only):
-- select m.id, m.profile_title_snap, m.profile_profession,
--        m.status, m.created_at,
--        (select count(*) from public.on_match_messages msg
--          where msg.match_id = m.id) as messages
--   from public.on_match_matches m order by m.created_at;
-- =====================================================================
begin;

do $$
declare
  v_pairs int;
  v_elec uuid; v_drv uuid; v_elec_created timestamptz;
  v_elec_status text; v_elec_post_dec text; v_elec_prof_dec text;
  v_msgs int; v_notifs int;
begin
  -- The mixed pair: same post+profile, one match labeled חשמלאי,
  -- one labeled נהג, and the נהג row holds messages that predate
  -- the חשמלאי row (written while the profile was still חשמלאי).
  with elec as (
    select * from public.on_match_matches
     where (profile_profession in ('חשמלאי', 'electrician')
            or profile_title_snap = 'חשמלאי')
       and coalesce(profile_profession, '') <> 'נהג'
  ), drv as (
    select * from public.on_match_matches
     where (profile_profession = 'נהג'
            or profile_title_snap like '%נהג%')
       and coalesce(profile_profession, '')
           not in ('חשמלאי', 'electrician')
  ), pairs as (
    select e.id as elec_id, d.id as drv_id,
           e.created_at as elec_created,
           e.status as elec_status,
           e.post_owner_decision as elec_post_dec,
           e.profile_owner_decision as elec_prof_dec
      from elec e
      join drv d
        on d.post_id = e.post_id
       and d.profile_id = e.profile_id
       and d.id <> e.id
     where exists (select 1 from public.on_match_messages msg
                    where msg.match_id = d.id
                      and msg.created_at < e.created_at)
  )
  select count(*), min(elec_id::text)::uuid, min(drv_id::text)::uuid,
         min(elec_created), min(elec_status),
         min(elec_post_dec), min(elec_prof_dec)
    into v_pairs, v_elec, v_drv, v_elec_created,
         v_elec_status, v_elec_post_dec, v_elec_prof_dec
    from pairs;

  if v_pairs = 0 then
    raise notice 'ADDENDUM 23: no mixed חשמלאי/נהג pair found — nothing changed. Run the diagnostic SELECT in the header to see the actual labels.';
    return;
  end if;
  if v_pairs > 1 then
    raise exception 'ADDENDUM 23 ABORT: % pairs match the mixed signature, expected exactly 1 — nothing changed. Inspect with the diagnostic SELECT in the header.', v_pairs;
  end if;
  if v_elec_status <> 'accepted'
     or v_elec_post_dec <> 'accepted'
     or v_elec_prof_dec <> 'accepted' then
    raise exception 'ADDENDUM 23 ABORT: the חשמלאי chat is not open (status %, decisions %/%) — moving messages there would hide them. Nothing changed.',
      v_elec_status, v_elec_post_dec, v_elec_prof_dec;
  end if;

  update public.on_match_messages
     set match_id = v_elec
   where match_id = v_drv
     and created_at < v_elec_created;
  get diagnostics v_msgs = row_count;

  update public.on_match_notifications
     set match_id = v_elec
   where match_id = v_drv
     and kind = 'new_message'
     and created_at < v_elec_created;
  get diagnostics v_notifs = row_count;

  update public.on_match_matches
     set updated_at = now()
   where id in (v_elec, v_drv);

  raise notice 'ADDENDUM 23: moved % old messages and % notifications from the נהג match (%) to the חשמלאי match (%). נהג is now a clean separate chat.',
    v_msgs, v_notifs, v_drv, v_elec;
end $$;

commit;

-- Result check (read-only, shown in the SQL Editor):
-- חשמלאי must hold the old messages; נהג must show 0 (or only
-- genuinely new נהג messages written after the repair).
select m.profile_title_snap, m.profile_profession, m.status,
       m.created_at,
       (select count(*) from public.on_match_messages msg
         where msg.match_id = m.id) as messages
  from public.on_match_matches m
 where m.profile_profession in ('חשמלאי', 'electrician', 'נהג')
    or m.profile_title_snap = 'חשמלאי'
    or m.profile_title_snap like '%נהג%'
 order by m.created_at;
