-- =====================================================================
-- ADDENDUM 20 — MATCH chat isolation (2026-12-31, client v91)
-- Bug reported by owner: as business, clicking the נהג (driver)
-- match opened the חשמלאי (electrician) conversation.
-- Root cause: one seeker profile per user (unique user_id+kind) and
-- unique(post_id, profile_id) on matches — changing the profile
-- profession from חשמלאי to נהג reused the SAME match row and the
-- SAME private chat, only the label changed.
-- Fix: snapshot profession/title on the match at creation and make
-- uniqueness profession-scoped:
--   unique(post_id, profile_id, post_profession, profile_profession)
-- A new profession now creates a NEW match with its own chat and
-- fresh mutual approval; the old chat stays untouched under its
-- original snapshot label. Changing back reopens the original
-- match/chat for that profession. Messages, decide, send and list
-- are unchanged (always by match id).
-- Existing rows are backfilled from the CURRENT profile/post, so a
-- conversation already mixed before this addendum keeps its history
-- (nothing is deleted); see the optional relabel at the end.
-- Run ONCE in the Supabase SQL Editor (owner approval). Guards make
-- a re-run safe. NOT deployed by the client build.
-- =====================================================================
begin;

alter table public.on_match_matches
  add column if not exists post_profession text,
  add column if not exists post_title_snap text,
  add column if not exists profile_profession text,
  add column if not exists profile_title_snap text;

update public.on_match_matches m set
  post_profession = coalesce(m.post_profession, po.profession),
  post_title_snap = coalesce(m.post_title_snap, po.title),
  profile_profession = coalesce(m.profile_profession, pr.profession),
  profile_title_snap = coalesce(m.profile_title_snap, pr.title)
from public.on_match_posts po, public.on_match_profiles pr
where po.id = m.post_id and pr.id = m.profile_id
  and (m.post_profession is null or m.profile_profession is null
       or m.post_title_snap is null or m.profile_title_snap is null);

alter table public.on_match_matches
  alter column post_profession set not null,
  alter column profile_profession set not null;

do $$ declare c text; begin
  select conname into c from pg_constraint
   where conrelid = 'public.on_match_matches'::regclass
     and contype = 'u'
     and pg_get_constraintdef(oid) = 'UNIQUE (post_id, profile_id)';
  if c is not null then
    execute format(
      'alter table public.on_match_matches drop constraint %I', c);
  end if;
  if not exists (select 1 from pg_constraint
      where conrelid = 'public.on_match_matches'::regclass
        and conname = 'on_match_matches_pair_profession_key') then
    alter table public.on_match_matches
      add constraint on_match_matches_pair_profession_key
      unique (post_id, profile_id, post_profession, profile_profession);
  end if;
end $$;

-- Matching engine: identical to ADDENDUM 19 except pair identity
-- includes both professions and inserts snapshot them.
create or replace function public.on_match_run_for_post(p_post_id uuid, p_action_budget int)
returns int language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_post public.on_match_posts; v_prof public.on_match_profiles;
  v_score int; v_reasons text[]; v_match uuid; v_new boolean;
  v_count int := 0; v_new_count int := 0; v_recent_new int;
  v_hourly_left int; v_want_kind text;
  -- Clamp the caller-supplied budget: never negative, never above
  -- the 20-action ceiling for a single call.
  v_budget int := least(20, greatest(0, coalesce(p_action_budget, 0)));
  -- Phase A collection: candidate profile ids/owners in scan order,
  -- whether each was a potential NEW pair (both recipients locked
  -- in phase B), and the recipient lock set.
  v_cand_ids uuid[] := '{}'; v_cand_owners uuid[] := '{}';
  v_cand_new boolean[] := '{}'; v_lock_uids uuid[] := '{}';
  v_new_collected int := 0; v_pending_collected int := 0;
  v_existing_status text; v_counterpart uuid;
  v_counterpart_recent int; v_i int; v_lock_uid uuid;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  if v_budget = 0 then return 0; end if;  -- no budget: no actions
  select * into v_post from public.on_match_posts where id = p_post_id and is_active;
  if not found then return 0; end if;
  v_want_kind := case when v_post.kind = 'job' then 'seeker' else 'partner' end;
  if v_uid <> v_post.user_id and not exists (
       select 1 from public.on_match_profiles
        where user_id = v_uid and kind = v_want_kind and is_active) then
    raise exception 'NOT_IN_CONTEXT';
  end if;
  -- Phase A: collect actionable candidates (score >= 40) in scan
  -- order, up to the budget of potential-new pairs AND up to the
  -- budget of existing-pending pairs, so pending refreshes are
  -- collected even when many new pairs precede them. Non-pending
  -- existing pairs are never actionable and are not collected.
  -- No locks are held yet and nothing is written in this phase.
  for v_prof in
    select * from public.on_match_profiles
     where kind = v_want_kind and is_active and user_id <> v_post.user_id
       -- Caller-scope: post owner sees eligible profiles; anyone else
       -- is matched only through their OWN profile.
       and (v_post.user_id = v_uid or user_id = v_uid)
       and not exists (select 1 from public.on_match_blocks b
         where (b.blocker_id = v_post.user_id and b.blocked_id = user_id)
            or (b.blocker_id = user_id and b.blocked_id = v_post.user_id))
     order by created_at desc
     limit 500
  loop
    exit when v_new_collected >= v_budget
          and v_pending_collected >= v_budget;
    select s.score into v_score from public.on_match_score(v_post, v_prof) s;
    if v_score < 40 then continue; end if;
    select m.status into v_existing_status from public.on_match_matches m
     where m.post_id = v_post.id and m.profile_id = v_prof.id
       and m.post_profession = v_post.profession
       and m.profile_profession = v_prof.profession;
    if found then
      if v_existing_status <> 'pending' then continue; end if;
      if v_pending_collected >= v_budget then continue; end if;
      v_pending_collected := v_pending_collected + 1;
      v_cand_new := v_cand_new || false;
    else
      if v_new_collected >= v_budget then continue; end if;
      v_new_collected := v_new_collected + 1;
      v_cand_new := v_cand_new || true;
      -- Both recipients of this potential new match join the lock
      -- set: post owner and profile owner (one of them is the
      -- caller, the other is the counterpart).
      v_lock_uids := v_lock_uids || v_post.user_id || v_prof.user_id;
    end if;
    v_cand_ids := v_cand_ids || v_prof.id;
    v_cand_owners := v_cand_owners || v_prof.user_id;
  end loop;
  -- Phase B: lock every potential recipient in ASCENDING uuid
  -- order (consistent global order, deadlock-free), before reading
  -- any quota or inserting anything. Locks are held to the end of
  -- the transaction; re-acquiring a lock already held by this
  -- transaction (on_match_opportunities pre-locked the union) is
  -- re-entrant and never waits.
  for v_lock_uid in
    select distinct u from unnest(v_lock_uids) as u order by u
  loop
    perform pg_advisory_xact_lock(
      hashtextextended('on_match_run_user:' || v_lock_uid::text, 0));
  end loop;
  -- Caller hourly quota, read only after the recipient locks are
  -- held, so no concurrent run can create a new match (and
  -- notification) for the caller between this count and our
  -- inserts. v5/v6: no early return when the quota is spent
  -- (v_hourly_left <= 0) — new pairs are skipped in phase C while
  -- pending refreshes still proceed within the action budget.
  select count(*) into v_recent_new from public.on_match_notifications
   where user_id = v_uid and kind = 'new_match'
     and created_at > now() - interval '1 hour';
  v_hourly_left := 60 - v_recent_new;
  -- Phase C: process only the collected candidates, in scan order,
  -- re-validating active/blocked/score/existing-status now.
  for v_i in 1 .. coalesce(array_length(v_cand_ids, 1), 0) loop
    if v_count >= v_budget then exit; end if;  -- budget spent: stop now
    select * into v_prof from public.on_match_profiles
     where id = v_cand_ids[v_i] and is_active
       and not exists (select 1 from public.on_match_blocks b
         where (b.blocker_id = v_post.user_id and b.blocked_id = user_id)
            or (b.blocker_id = user_id and b.blocked_id = v_post.user_id));
    if not found then continue; end if;  -- deactivated/blocked: defer
    select s.score, s.reasons into v_score, v_reasons
      from public.on_match_score(v_post, v_prof) s;
    if v_score < 40 then continue; end if;
    select m.status into v_existing_status from public.on_match_matches m
     where m.post_id = v_post.id and m.profile_id = v_prof.id
       and m.post_profession = v_post.profession
       and m.profile_profession = v_prof.profession;
    if found and v_existing_status <> 'pending' then
      continue;  -- decided/ended/blocked meanwhile: not an action
    end if;
    if not found then
      -- Potential NEW match. It may be created only if it was
      -- collected as new in phase A, i.e. both recipients' locks
      -- are held; a pair collected as pending whose row vanished
      -- concurrently is deferred, never recreated unlocked.
      if not v_cand_new[v_i] then continue; end if;
      -- Caller quota spent: skip new matches only (v5).
      if v_new_count >= v_hourly_left then continue; end if;
      -- Counterpart quota, counted under the counterpart's lock
      -- (including notifications created earlier in this same
      -- transaction): a recipient at 60/hour gets no new match,
      -- whoever operates the run. Skipping consumes no budget.
      v_counterpart := case when v_post.user_id = v_uid
                            then v_cand_owners[v_i]
                            else v_post.user_id end;
      select count(*) into v_counterpart_recent
        from public.on_match_notifications
       where user_id = v_counterpart and kind = 'new_match'
         and created_at > now() - interval '1 hour';
      if v_counterpart_recent >= 60 then continue; end if;
    end if;
    insert into public.on_match_matches
      (post_id, profile_id, post_owner, profile_owner, score, reasons,
       post_profession, post_title_snap,
       profile_profession, profile_title_snap)
    values (v_post.id, v_prof.id, v_post.user_id, v_prof.user_id,
       v_score, v_reasons,
       v_post.profession, v_post.title, v_prof.profession, v_prof.title)
    on conflict (post_id, profile_id, post_profession, profile_profession)
      do update
      set score = excluded.score, reasons = excluded.reasons, updated_at = now()
      where public.on_match_matches.status = 'pending'
    returning id, (xmax = 0) into v_match, v_new;
    if v_match is not null then
      -- One match action: a new match OR a pending refresh. Both
      -- consume the caller's action budget (v4). A pair inserted
      -- concurrently by the other party before phase B turns our
      -- insert into a refresh (v_new = false): no notification, no
      -- hourly-quota consumption on either side.
      v_count := v_count + 1;
      if v_new then
        v_new_count := v_new_count + 1;
        perform public.on_match_notify(v_post.user_id, 'new_match',
          'התאמה חדשה ב-MATCH', v_post.title, v_match);
        perform public.on_match_notify(v_prof.user_id, 'new_match',
          'התאמה חדשה ב-MATCH', v_post.title, v_match);
      end if;
      if v_count >= v_budget then exit; end if;  -- budget spent: stop now
    end if;
  end loop;
  return v_count;
end $$;

-- Match list: labels come from the match snapshot, so an old
-- חשמלאי chat keeps its label after the profile becomes נהג.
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
        'availability', pr.availability, 'created_at', m.created_at)
        order by m.score desc)
      from public.on_match_matches m
      join public.on_match_posts po on po.id = m.post_id
      join public.on_match_profiles pr on pr.id = m.profile_id
      where m.post_owner = v_uid or m.profile_owner = v_uid), '[]'::jsonb),
    'notifications', coalesce((select jsonb_agg(to_jsonb(n)
        order by n.created_at desc)
      from (select * from public.on_match_notifications
             where user_id = v_uid order by created_at desc limit 30) n),
      '[]'::jsonb));
end $$;

commit;

-- Verify (read-only):
-- select id, status, post_profession, profile_profession, created_at
--   from public.on_match_matches order by created_at;
--
-- OPTIONAL one-time relabel for the already-mixed pair (owner,
-- 2026-12-31): the pre-existing chat was created with the חשמלאי
-- profile but backfilled above as נהג (current profile). To split
-- it, relabel that ONE match back to חשמלאי; the next
-- "מצא התאמות" run then creates a fresh נהג match with its own
-- empty chat and fresh mutual approval. Replace the id first:
-- update public.on_match_matches
--    set profile_profession = 'חשמלאי', profile_title_snap = 'חשמלאי'
--  where id = '<match-id-from-verify-query>';
