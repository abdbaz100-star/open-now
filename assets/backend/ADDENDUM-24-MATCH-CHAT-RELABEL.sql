-- =====================================================================
-- ADDENDUM 24 — MATCH data repair, take 2: relabel, don't move
-- (2026-12-31, client v95) — supersedes ADDENDUM 23.
--
-- Why ADDENDUM 23 changed nothing (owner ran it, 2026-12-31):
-- its result SELECT printed 3 rows, ALL labeled נהג, accepted,
-- with 4 and 2 messages — and NO חשמלאי row at all. ADDENDUM 23
-- assumed an empty חשמלאי match already existed and tried to MOVE
-- the old messages into it; with no חשמלאי row its pair search
-- found 0 pairs, printed a notice, and returned without touching
-- anything. There is no חשמלאי row because ADDENDUM 20 backfilled
-- the one pre-existing match with the then-current profile (נהג),
-- and a חשמלאי row is only created if the profile becomes
-- חשמלאי again and matching re-runs — that never happened.
--
-- The fix that matches the real data: the 4-message נהג row IS
-- the old חשמלאי conversation (first message "שלום, בדיקת MATCH",
-- 2026-12-31 13:28, then 13:30–13:32). So RELABEL that one row
-- back to חשמלאי (title חשמלאי, profession electrician — exactly
-- as its card showed) instead of moving messages anywhere:
--   * no message is moved or deleted — all 4 stay on the same
--     match id, notifications and unread counts follow as-is;
--   * the other נהג rows (2 messages, and the rest) are not
--     touched and stay separate נהג chats;
--   * next matching run creates a fresh נהג match for that post
--     if the profile is still נהג, with its own empty chat.
-- Identification is by signature, not by count: the ONE match
-- whose FIRST message contains 'בדיקת MATCH' on 2026-12-31.
-- Guards abort with rollback (nothing changed) if that signature
-- matches 0 or 2+ rows, if the row is not נהג-labeled/accepted,
-- or if a חשמלאי row for the same post+profile already exists.
-- Safe to re-run: once relabeled, a second run reports
-- "already repaired" and changes nothing. Message totals before
-- and after are asserted equal — deletion is impossible here.
-- Run ONCE in the Supabase SQL Editor (owner approval). NOT
-- deployed by the client build. The final SELECT prints ALL
-- matches with message counts: expect חשמלאי/electrician with
-- the 4 old messages, נהג rows with 2 and the rest unchanged.
--
-- Optional diagnostic BEFORE running (read-only):
-- select m.id, m.profile_title_snap, m.profile_profession,
--        m.post_title_snap, m.post_profession, m.status,
--        m.created_at,
--        (select count(*) from public.on_match_messages msg
--          where msg.match_id = m.id) as messages,
--        (select msg.body from public.on_match_messages msg
--          where msg.match_id = m.id
--          order by msg.created_at, msg.id limit 1) as first_message
--   from public.on_match_matches m order by m.created_at;
-- =====================================================================
begin;

do $$
declare
  v_row record;
  v_found int := 0;
  v_conflict int;
  v_msgs int;
  v_total_before int;
  v_total_after int;
begin
  select count(*) into v_total_before
    from public.on_match_messages;

  -- The חשמלאי-era conversation: its first message is the known
  -- 2026-12-31 test message, whatever label the row carries now.
  for v_row in
    select m.id, m.post_id, m.profile_id, m.post_profession,
           m.profile_profession, m.profile_title_snap, m.status,
           m.post_owner_decision, m.profile_owner_decision
      from public.on_match_matches m
      join (select distinct on (msg.match_id)
                   msg.match_id, msg.body, msg.created_at
              from public.on_match_messages msg
             order by msg.match_id, msg.created_at, msg.id) f
        on f.match_id = m.id
     where f.body like '%בדיקת MATCH%'
       and f.created_at::date = date '2026-12-31'
  loop
    v_found := v_found + 1;
  end loop;

  if v_found <> 1 then
    raise exception 'ADDENDUM 24 ABORT: % matches start with the בדיקת MATCH message, expected exactly 1 — nothing changed. Run the diagnostic SELECT in the header.', v_found;
  end if;

  if v_row.profile_profession in ('חשמלאי', 'electrician')
     or v_row.profile_title_snap = 'חשמלאי' then
    raise notice 'ADDENDUM 24: already repaired — the בדיקת MATCH conversation is labeled חשמלאי (%). Nothing changed.', v_row.id;
    return;
  end if;

  if v_row.profile_profession <> 'נהג'
     and coalesce(v_row.profile_title_snap, '') not like '%נהג%' then
    raise exception 'ADDENDUM 24 ABORT: the בדיקת MATCH conversation is labeled % / %, not נהג — nothing changed. Run the diagnostic SELECT in the header.',
      v_row.profile_title_snap, v_row.profile_profession;
  end if;

  if v_row.status <> 'accepted'
     or v_row.post_owner_decision <> 'accepted'
     or v_row.profile_owner_decision <> 'accepted' then
    raise exception 'ADDENDUM 24 ABORT: the conversation is not open (status %, decisions %/%) — relabeling could hide it. Nothing changed.',
      v_row.status, v_row.post_owner_decision,
      v_row.profile_owner_decision;
  end if;

  select count(*) into v_conflict
    from public.on_match_matches m
   where m.id <> v_row.id
     and m.post_id = v_row.post_id
     and m.profile_id = v_row.profile_id
     and m.post_profession = v_row.post_profession
     and m.profile_profession in ('חשמלאי', 'electrician');
  if v_conflict > 0 then
    raise exception 'ADDENDUM 24 ABORT: a חשמלאי row already exists for this post+profile — relabeling would collide. Nothing changed.';
  end if;

  select count(*) into v_msgs
    from public.on_match_messages
   where match_id = v_row.id;

  -- The whole repair: one label change on one row. Messages,
  -- notifications, decisions and status are not touched.
  update public.on_match_matches
     set profile_profession = 'electrician',
         profile_title_snap = 'חשמלאי',
         updated_at = now()
   where id = v_row.id;

  select count(*) into v_total_after
    from public.on_match_messages;
  if v_total_after <> v_total_before then
    raise exception 'ADDENDUM 24 ABORT: message total changed (% -> %) — rolled back, nothing changed.',
      v_total_before, v_total_after;
  end if;

  raise notice 'ADDENDUM 24: relabeled match % from נהג to חשמלאי/electrician. Its % messages stayed in place (total messages % before and after — none moved, none deleted). The other נהג chats are untouched.',
    v_row.id, v_msgs, v_total_after;
end $$;

commit;

-- Result check (read-only, shown in the SQL Editor): ALL matches,
-- so nothing is hidden by a filter. Expect one חשמלאי/electrician
-- row holding the 4 old messages (first 13:28, last 13:32 on
-- 2026-12-31) and the נהג rows unchanged (2 messages and the rest).
select m.profile_title_snap, m.profile_profession,
       m.post_title_snap, m.post_profession, m.status,
       m.created_at,
       (select count(*) from public.on_match_messages msg
         where msg.match_id = m.id) as messages,
       (select min(msg.created_at) from public.on_match_messages msg
         where msg.match_id = m.id) as first_message_at,
       (select max(msg.created_at) from public.on_match_messages msg
         where msg.match_id = m.id) as last_message_at
  from public.on_match_matches m
 order by m.created_at;
