
-- =====================================================================
-- ADDENDUM 19 — OPEN NOW MATCH (2026-12-31, v6 focused fix after
-- review of v5) — additive only. NOT deployed; run only on explicit
-- owner approval, ONCE, in the Supabase SQL Editor. v6 supersedes
-- v5 (also never deployed) with ONE change: the 60-new-matches-
-- per-hour quota is now enforced atomically for EVERY recipient of
-- a new match, not only for the user operating the match run.
-- Every new match notifies BOTH parties, so before creating one
-- the run locks both recipients (blocking advisory locks acquired
-- in ascending uuid order — see RECIPIENT LOCKS below) and checks
-- both recipients' hourly counts under those locks; two different
-- operators running concurrently therefore cannot both create new
-- matches for the same recipient past 60/hour, and the consistent
-- lock order prevents deadlock. Per owner instruction the
-- provenance marker is intentionally UNCHANGED
-- ('OPEN-NOW-ADDENDUM-19-MATCH-v4' in this file and in the
-- rollback), rollback protection is unchanged, and the rollback
-- file needs no compatibility change (no object or signature
-- changed; still exactly 7 tables + 15 functions). The 20-action
-- cap per on_match_opportunities() CALL in total across all posts
-- (remaining-budget passing), pending refreshes continuing after
-- a spent hourly quota (v5), Remote +15, and preflight coverage
-- of domain/enum types are unchanged.
-- Independent matching center: job seekers, employers, partnerships,
-- mutual-consent contact, private messages, block/report, in-app
-- notifications.
--
-- NEW-OBJECTS-ONLY (NO-GO fix 1): this migration creates exactly
-- 7 tables + 15 functions and refuses to touch anything pre-existing.
-- A preflight guard aborts the whole transaction if ANY public object
-- named on_match* already exists (relation of any kind, function, or
-- user-defined type: composite, domain, enum, range, multirange), so
-- it can never reuse, replace or alter an existing OPEN NOW object.
-- It is therefore NOT re-runnable: a second run aborts by design.
-- Every created object is stamped with the provenance marker
-- 'OPEN-NOW-ADDENDUM-19-MATCH-v4' (object comment); the matching
-- ROLLBACK-ADDENDUM-19.sql verifies that marker on every object
-- before dropping anything and aborts, deleting nothing, if any
-- object lacks it.
--
-- Privacy model (server-enforced, not UI-only):
-- * on_match_profiles / on_match_posts: RLS own-rows only. No user can
--   read another user's profile/post row directly (no name, phone or
--   email columns exist in these tables at all).
-- * Counterpart summaries come only from SECURITY DEFINER RPCs that
--   return profession/skills/area/etc. — never identity or contact.
-- * Chat (on_match_messages): sending requires BOTH decisions
--   'accepted' (status='accepted'). Reading history is uniform in the
--   direct RLS policy and in on_match_messages_list: participants may
--   read while status is 'accepted' or 'ended' (both decisions were
--   'accepted'); never for pending/declined/blocked.
-- * Blocks prevent new matches and close existing ones.
-- * Anti-spam: messages rate-limited per sender; matches are created
--   only by the matching engine for score >= 40; no bulk outreach RPC.
-- * Matching runs are scoped to the requesting user (NO-GO fix 3):
--   on_match_run_for_post only creates/refreshes pairs the caller is
--   a party to; repeat runs never re-notify an existing match.
--   Concurrency/quota (v6): a new match notifies BOTH parties, so
--   the 60-new-matches-per-hour quota is enforced per RECIPIENT:
--   before any new match is created, both recipients are locked
--   (blocking advisory locks, ascending uuid order) and both
--   hourly counts are checked under those locks. Two different
--   operators running concurrently cannot bypass a shared
--   recipient's quota, and the consistent lock order prevents
--   deadlock (see RECIPIENT LOCKS at on_match_run_for_post).
--   ACTION CAP (v4, final owner definition
--   2026-12-31): one on_match_opportunities() call performs at most
--   20 match actions TOTAL across ALL posts it scans — not 20 per
--   post. It starts with a budget of 20 and passes only the
--   REMAINING budget to each on_match_run_for_post(post, budget)
--   call; the budget never resets when moving to the next post, and
--   scanning stops immediately once 20 actions are done (later posts
--   get no call at all). New matches and refreshes of existing
--   pending matches both consume budget. A spent hourly quota skips
--   new matches only; pending refreshes still run within that
--   budget (v5). The single-post entry
--   points (on_match_candidates, on_match_upsert_post) pass a budget
--   of 20 for that one post.
-- * Remote scoring is an intentional owner decision (2026-12-31):
--   +15 when either side is 'remote'. Do not "fix" this.
-- =====================================================================
begin;

-- Preflight: abort (nothing created, nothing altered) if any MATCH
-- object name is already taken in schema public.
do $$
declare v_existing text;
begin
  select string_agg(obj, ', ' order by obj) into v_existing from (
    select 'relation public.' || c.relname as obj
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'public' and c.relname like 'on\_match%'
    union all
    select 'function public.' || p.proname || '('
           || pg_get_function_identity_arguments(p.oid) || ')'
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname like 'on\_match%'
    union all
    -- Every user-defined type kind (v3: not composite only — a
    -- pre-existing on_match* domain/enum/range/multirange must abort
    -- too). 'b' base types are excluded: array types are named
    -- _on_match* and never match the prefix; pseudo-types cannot be
    -- user-created in public.
    select (case t.typtype
              when 'd' then 'domain public.'
              when 'e' then 'enum public.'
              when 'r' then 'range type public.'
              when 'm' then 'multirange type public.'
              else 'type public.' end) || t.typname
      from pg_type t join pg_namespace n on n.oid = t.typnamespace
     where n.nspname = 'public' and t.typname like 'on\_match%'
       and t.typtype in ('c','d','e','r','m')
  ) s;
  if v_existing is not null then
    raise exception
      'ADDENDUM 19 ABORTED: on_match objects already exist (%). '
      'Nothing was created or altered. Investigate before retrying; '
      'do not reuse or replace existing objects.', v_existing;
  end if;
end $$;

create table public.on_match_profiles (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in ('seeker','partner')),
  title text not null check (char_length(title) between 1 and 300),
  profession text not null check (char_length(profession) between 1 and 300),
  skills text[] not null default '{}',
  experience_years int not null default 0 check (experience_years between 0 and 70),
  education text not null default '',
  certifications text not null default '',
  area text not null default '',
  work_mode text not null default 'any'
    check (work_mode in ('any','remote','onsite','hybrid')),
  availability text not null default '',
  conditions text not null default '',
  seeking text not null default '',
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (user_id, kind)
);

create table public.on_match_posts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in ('job','collab')),
  title text not null check (char_length(title) between 1 and 300),
  profession text not null check (char_length(profession) between 1 and 300),
  skills text[] not null default '{}',
  experience_min int not null default 0 check (experience_min between 0 and 70),
  area text not null default '',
  work_mode text not null default 'any'
    check (work_mode in ('any','remote','onsite','hybrid')),
  salary_text text not null default '',
  conditions text not null default '',
  description text not null default '',
  partner_type text not null default '',
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.on_match_matches (
  id uuid primary key default gen_random_uuid(),
  post_id uuid not null references public.on_match_posts(id) on delete cascade,
  profile_id uuid not null references public.on_match_profiles(id) on delete cascade,
  post_owner uuid not null references auth.users(id) on delete cascade,
  profile_owner uuid not null references auth.users(id) on delete cascade,
  score int not null default 0 check (score between 0 and 100),
  reasons text[] not null default '{}',
  status text not null default 'pending'
    check (status in ('pending','accepted','declined','ended','blocked')),
  post_owner_decision text not null default 'pending'
    check (post_owner_decision in ('pending','accepted','declined')),
  profile_owner_decision text not null default 'pending'
    check (profile_owner_decision in ('pending','accepted','declined')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (post_id, profile_id),
  check (post_owner <> profile_owner)
);

create table public.on_match_messages (
  id uuid primary key default gen_random_uuid(),
  match_id uuid not null references public.on_match_matches(id) on delete cascade,
  sender_id uuid not null references auth.users(id) on delete cascade,
  body text not null check (char_length(body) between 1 and 2000),
  created_at timestamptz not null default now()
);

create table public.on_match_blocks (
  id uuid primary key default gen_random_uuid(),
  blocker_id uuid not null references auth.users(id) on delete cascade,
  blocked_id uuid not null references auth.users(id) on delete cascade,
  reason text not null default '',
  created_at timestamptz not null default now(),
  unique (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);

create table public.on_match_reports (
  id uuid primary key default gen_random_uuid(),
  reporter_id uuid not null references auth.users(id) on delete cascade,
  reported_id uuid not null references auth.users(id) on delete cascade,
  match_id uuid references public.on_match_matches(id) on delete set null,
  reason text not null default '',
  created_at timestamptz not null default now()
);

create table public.on_match_notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null,
  title text not null default '',
  body text not null default '',
  match_id uuid references public.on_match_matches(id) on delete cascade,
  is_read boolean not null default false,
  created_at timestamptz not null default now()
);

create index on_match_profiles_kind_idx
  on public.on_match_profiles (kind, is_active);
create index on_match_posts_kind_idx
  on public.on_match_posts (kind, is_active);
create index on_match_messages_match_idx
  on public.on_match_messages (match_id, created_at);
create index on_match_notifications_user_idx
  on public.on_match_notifications (user_id, is_read, created_at desc);

alter table public.on_match_profiles enable row level security;
alter table public.on_match_posts enable row level security;
alter table public.on_match_matches enable row level security;
alter table public.on_match_messages enable row level security;
alter table public.on_match_blocks enable row level security;
alter table public.on_match_reports enable row level security;
alter table public.on_match_notifications enable row level security;

-- Own-rows only. Counterpart data is never exposed by table policies;
-- it flows only through the anonymized RPCs below.
create policy on_match_profiles_own on public.on_match_profiles
  for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy on_match_posts_own on public.on_match_posts
  for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy on_match_matches_participant on public.on_match_matches
  for select using (post_owner = auth.uid() or profile_owner = auth.uid());
-- Read rule identical to on_match_messages_list (NO-GO fix 4):
-- participants may read history while 'accepted' or 'ended', provided
-- both sides had accepted. Sending stays 'accepted'-only (RPC check).
create policy on_match_messages_participant on public.on_match_messages
  for select using (exists (
    select 1 from public.on_match_matches m
     where m.id = match_id and m.status in ('accepted','ended')
       and m.post_owner_decision = 'accepted'
       and m.profile_owner_decision = 'accepted'
       and (m.post_owner = auth.uid() or m.profile_owner = auth.uid())));
create policy on_match_blocks_own on public.on_match_blocks
  for all using (blocker_id = auth.uid()) with check (blocker_id = auth.uid());
create policy on_match_reports_own on public.on_match_reports
  for select using (reporter_id = auth.uid());
create policy on_match_notifications_own on public.on_match_notifications
  for select using (user_id = auth.uid());

revoke all on public.on_match_profiles, public.on_match_posts,
  public.on_match_matches, public.on_match_messages,
  public.on_match_blocks, public.on_match_reports,
  public.on_match_notifications from anon;
grant select, insert, update, delete
  on public.on_match_profiles, public.on_match_posts,
     public.on_match_blocks to authenticated;
grant select on public.on_match_matches, public.on_match_messages,
  public.on_match_reports, public.on_match_notifications to authenticated;

-- ---------- MATCH AI scoring (profession/skills/area/mode/experience) --
create function public.on_match_score(
  p_post public.on_match_posts, p_profile public.on_match_profiles,
  out score int, out reasons text[])
language plpgsql immutable set search_path = public as $$
declare
  v_hit int; v_want int;
begin
  score := 0; reasons := '{}';
  if lower(trim(p_post.profession)) = lower(trim(p_profile.profession))
     or position(lower(trim(p_profile.profession)) in lower(trim(p_post.profession))) > 0
     or position(lower(trim(p_post.profession)) in lower(trim(p_profile.profession))) > 0 then
    score := score + 35; reasons := array_append(reasons, 'profession');
  end if;
  select count(*) into v_want from unnest(p_post.skills);
  select count(*) into v_hit from unnest(p_post.skills) w
   where lower(trim(w)) in (select lower(trim(h)) from unnest(p_profile.skills) h);
  if v_want > 0 and v_hit > 0 then
    score := score + round(35.0 * v_hit / v_want)::int;
    reasons := array_append(reasons, 'skills:' || v_hit || '/' || v_want);
  end if;
  -- Owner decision 2026-12-31: +15 if EITHER side is remote
  -- (intentional business rule; reviewed in NO-GO and kept as-is).
  if p_post.work_mode = 'remote' or p_profile.work_mode = 'remote' then
    score := score + 15; reasons := array_append(reasons, 'remote');
  elsif p_post.area <> '' and lower(trim(p_post.area)) = lower(trim(p_profile.area)) then
    score := score + 15; reasons := array_append(reasons, 'area');
  end if;
  if p_post.work_mode = 'any' or p_profile.work_mode = 'any'
     or p_post.work_mode = p_profile.work_mode then
    score := score + 10; reasons := array_append(reasons, 'work_mode');
  end if;
  if p_profile.experience_years >= p_post.experience_min then
    score := score + 5; reasons := array_append(reasons, 'experience');
  end if;
  score := least(100, score);
end $$;

create function public.on_match_notify(
  p_user uuid, p_kind text, p_title text, p_body text, p_match uuid)
returns void language sql security definer set search_path = public as $$
  insert into public.on_match_notifications (user_id, kind, title, body, match_id)
  values (p_user, p_kind, p_title, p_body, p_match)
$$;

-- Create/refresh match rows for one post, scoped to the REQUESTING
-- user only (NO-GO fix 3): the caller must be a party to every pair
-- touched — either the post owner (matching against eligible
-- profiles) or the owner of an eligible profile (matching only that
-- own profile against the post). A caller can never create matches
-- or notifications between two other users.
-- Controls (v6):
-- * RECIPIENT LOCKS + PER-RECIPIENT HOURLY QUOTA: every NEW match
--   creates a 'new_match' notification for BOTH parties (post owner
--   and profile owner), so the 60-new-matches-per-hour quota must
--   hold for every recipient, not only for the operator. (v5 locked
--   only the operator: two different operators could concurrently
--   create new matches involving the same third recipient and push
--   that recipient past 60 notifications/hour.) Invariant in v6: a
--   'new_match' notification for user U is created only by a
--   transaction holding U's advisory lock
--   ('on_match_run_user:<U>'), after checking U's hourly count
--   under that lock. Any other run that could notify U must first
--   acquire the same lock and therefore waits until this
--   transaction commits/rolls back, then re-reads U's count
--   including this run's committed notifications (READ COMMITTED)
--   — check-and-consume is atomic per recipient, whoever operates
--   the run. The caller's own quota is checked the same way (the
--   caller is always one of the two recipients).
-- * DEADLOCK-FREE LOCK ORDER: recipient locks are always acquired
--   as one batch in ASCENDING uuid order, before any quota read or
--   insert, and no recipient lock is ever acquired afterwards in
--   the same call. A waiting transaction therefore holds only
--   locks smaller than the lock it waits for, so no wait cycle can
--   form. on_match_opportunities pre-locks the union of the caller
--   and every scanned post owner in the same ascending order
--   before its loop, so the per-post calls only re-acquire locks
--   already held (re-entrant, never wait) and cannot acquire a
--   smaller lock after a larger one across posts. Each RPC runs in
--   its own transaction (PostgREST); advisory xact locks release
--   at commit/rollback, including on error.
-- * THREE PHASES: (A) collect actionable candidates in scan order
--   (score >= 40; existing pending pairs and potential new pairs,
--   up to the action budget of each kind, so a spent hourly quota
--   can never starve pending refreshes collected after new pairs);
--   (B) lock both recipients of every collected potential-new pair
--   in ascending uuid order; (C) process only the collected
--   candidates, re-validating active/blocked/score/existing-status
--   at insert time. Candidates beyond the collected budget, or
--   whose score/block state changed after phase A, are deferred
--   to the next run — never created without both recipient locks.
--   A collected pending pair whose row vanished concurrently is
--   likewise deferred rather than recreated unlocked.
-- * HOURLY QUOTA: at most 60 NEW matches per recipient per hour,
--   enforced exactly for both parties: the caller may create at
--   most (60 - caller's new matches in the last hour) new matches
--   (v_hourly_left, read after locking), and a pair is skipped if
--   the counterpart already has 60 'new_match' notifications in
--   the last hour (counted under the counterpart's lock, including
--   notifications created earlier in this same transaction).
--   Counted via 'new_match' notifications (exactly one per new
--   match per party). A spent quota on either side skips NEW
--   matches only and consumes no action budget; refreshes of
--   existing pending matches still proceed (v5, no early return).
-- * ACTION BUDGET (v4): the caller supplies p_action_budget — the
--   maximum match ACTIONS this call may perform: new matches PLUS
--   refreshes of existing still-pending matches combined (v_count).
--   The budget is clamped to 0..20 inside, so no caller can exceed
--   20 actions in one call, and a budget of 0 (or null/negative)
--   performs no action at all. The loop stops immediately when
--   v_count reaches the budget. The return value is the number of
--   actions actually performed, so on_match_opportunities can deduct
--   it from its call-wide budget of 20 and pass only the remainder
--   to the next post — the budget is never reset between posts.
--   Pairs that already exist in a non-pending state are not touched
--   and do not consume budget; sub-threshold scores (< 40) do not
--   either. Repeat runs never re-notify.
-- Internal helper: not callable by clients (execute revoked below),
-- and it still checks auth.uid() itself so no future grant can widen
-- its scope.
create function public.on_match_run_for_post(p_post_id uuid, p_action_budget int)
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
     where m.post_id = v_post.id and m.profile_id = v_prof.id;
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
     where m.post_id = v_post.id and m.profile_id = v_prof.id;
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
      (post_id, profile_id, post_owner, profile_owner, score, reasons)
    values (v_post.id, v_prof.id, v_post.user_id, v_prof.user_id, v_score, v_reasons)
    on conflict (post_id, profile_id) do update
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

create function public.on_match_upsert_profile(
  p_kind text, p_title text, p_profession text, p_skills text[],
  p_experience_years int, p_education text, p_certifications text,
  p_area text, p_work_mode text, p_availability text,
  p_conditions text, p_seeking text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  insert into public.on_match_profiles
    (user_id, kind, title, profession, skills, experience_years, education,
     certifications, area, work_mode, availability, conditions, seeking, is_active)
  values (auth.uid(), p_kind, p_title, p_profession,
     coalesce(p_skills, '{}'), coalesce(p_experience_years, 0),
     coalesce(p_education, ''), coalesce(p_certifications, ''),
     coalesce(p_area, ''), coalesce(p_work_mode, 'any'),
     coalesce(p_availability, ''), coalesce(p_conditions, ''),
     coalesce(p_seeking, ''), true)
  on conflict (user_id, kind) do update set
     title = excluded.title, profession = excluded.profession,
     skills = excluded.skills, experience_years = excluded.experience_years,
     education = excluded.education, certifications = excluded.certifications,
     area = excluded.area, work_mode = excluded.work_mode,
     availability = excluded.availability, conditions = excluded.conditions,
     seeking = excluded.seeking, is_active = true, updated_at = now()
  returning id into v_id;
  return v_id;
end $$;

create function public.on_match_upsert_post(
  p_id uuid, p_kind text, p_title text, p_profession text, p_skills text[],
  p_experience_min int, p_area text, p_work_mode text, p_salary_text text,
  p_conditions text, p_description text, p_partner_type text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_id is not null then
    update public.on_match_posts set
      title = p_title, profession = p_profession,
      skills = coalesce(p_skills, '{}'),
      experience_min = coalesce(p_experience_min, 0),
      area = coalesce(p_area, ''), work_mode = coalesce(p_work_mode, 'any'),
      salary_text = coalesce(p_salary_text, ''),
      conditions = coalesce(p_conditions, ''),
      description = coalesce(p_description, ''),
      partner_type = coalesce(p_partner_type, ''),
      is_active = true, updated_at = now()
     where id = p_id and user_id = auth.uid()
    returning id into v_id;
    if v_id is null then raise exception 'NOT_OWNER'; end if;
  else
    insert into public.on_match_posts
      (user_id, kind, title, profession, skills, experience_min, area,
       work_mode, salary_text, conditions, description, partner_type)
    values (auth.uid(), p_kind, p_title, p_profession,
       coalesce(p_skills, '{}'), coalesce(p_experience_min, 0),
       coalesce(p_area, ''), coalesce(p_work_mode, 'any'),
       coalesce(p_salary_text, ''), coalesce(p_conditions, ''),
       coalesce(p_description, ''), coalesce(p_partner_type, ''))
    returning id into v_id;
  end if;
  -- A suitable new opportunity notifies matching profiles immediately.
  -- Caller is the post owner, so the run is in-context; the
  -- recipient locks (ascending uuid order), a 20-action budget for
  -- this one post, and the atomic per-recipient 60/hour new-match
  -- quota inside on_match_run_for_post apply.
  perform public.on_match_run_for_post(v_id, 20);
  return v_id;
end $$;

-- Employer / post owner: (re)run matching for my own post, with a
-- 20-action budget for that single post (new + pending refreshes).
create function public.on_match_candidates(p_post_id uuid)
returns int language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  if not exists (select 1 from public.on_match_posts
                  where id = p_post_id and user_id = auth.uid()) then
    raise exception 'NOT_OWNER';
  end if;
  return public.on_match_run_for_post(p_post_id, 20);
end $$;

-- Seeker / partner: run matching for active posts that fit MY
-- profiles (job posts for seeker profile, collab posts for partner).
-- on_match_run_for_post scopes each run to my own profile, so this
-- can only create matches/notifications involving me — never pairs
-- between other users (NO-GO fix 3). Scan is capped at the 200 most
-- recent posts.
-- ACTION CAP (v4, final owner definition): this call performs at
-- most 20 match actions TOTAL across all scanned posts — NOT 20 per
-- post. It starts with v_budget = 20; each post receives only the
-- remaining budget, the actions it performs are deducted, and the
-- budget is never reset for the next post. Once the budget reaches
-- zero the loop exits immediately and later posts are not called at
-- all (zero actions there). New matches and pending refreshes both
-- consume budget. Before the loop, the union of the caller and
-- every scanned post owner is pre-locked in ascending uuid order
-- and held for the whole transaction, so each per-post call only
-- re-acquires recipient locks already held (re-entrant, never
-- waits) — lock acquisition order stays globally consistent
-- across posts (deadlock-free) and the per-recipient 60/hour
-- new-match quota stays atomic across the whole call. The scanned
-- post list is collected once, before locking; posts created
-- after that snapshot are deferred to the next call.
create function public.on_match_opportunities()
returns int language plpgsql security definer set search_path = public as $$
declare
  v_post_ids uuid[];
  v_total int := 0;
  v_budget int := 20;  -- call-wide budget: 20 actions total, all posts
  v_done int; v_i int; v_lock_uid uuid;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  -- Collect the scanned posts once (200 most recent, as before).
  select coalesce(array_agg(p.id order by p.created_at desc), '{}')
    into v_post_ids
    from (select p.id, p.created_at from public.on_match_posts p
           where p.is_active and p.user_id <> auth.uid()
             and exists (select 1 from public.on_match_profiles pr
                          where pr.user_id = auth.uid() and pr.is_active
                            and ((p.kind = 'job' and pr.kind = 'seeker')
                              or (p.kind = 'collab' and pr.kind = 'partner')))
           order by p.created_at desc
           limit 200) p;
  -- Pre-lock the union of the caller and every scanned post owner
  -- in ASCENDING uuid order (at most 201 locks, held only for this
  -- transaction). Every new match this call can create notifies
  -- the caller and one of these post owners, so the per-post
  -- recipient locks in on_match_run_for_post are already held and
  -- re-acquiring them never waits — no lock is ever acquired out
  -- of ascending order across posts, hence no deadlock, and no
  -- concurrent operator can create a new match for the caller or
  -- for a scanned post owner past their 60/hour quota meanwhile.
  for v_lock_uid in
    select distinct u from (
      select auth.uid() as u
      union all
      select p.user_id from public.on_match_posts p
       where p.id = any (v_post_ids)
    ) s order by u
  loop
    perform pg_advisory_xact_lock(
      hashtextextended('on_match_run_user:' || v_lock_uid::text, 0));
  end loop;
  for v_i in 1 .. coalesce(array_length(v_post_ids, 1), 0) loop
    exit when v_budget <= 0;  -- 20 actions done: stop, no more posts
    v_done := public.on_match_run_for_post(v_post_ids[v_i], v_budget);
    v_total := v_total + v_done;
    v_budget := v_budget - v_done;  -- remainder only; never reset
  end loop;
  return v_total;  -- always <= 20
end $$;

-- Everything the center needs in one call. Counterpart summaries are
-- anonymized: profession/skills/area/conditions only, no identity.
create function public.on_match_my()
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
        'post_kind', po.kind, 'post_title', po.title,
        'profile_title', pr.title,
        'profession', case when m.post_owner = v_uid
          then pr.profession else po.profession end,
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

-- Mutual consent: each side decides for itself only. Chat opens
-- (status='accepted') only when both accepted; any decline closes.
create function public.on_match_decide(
  p_match_id uuid, p_decision text)
returns text language plpgsql security definer set search_path = public as $$
declare m public.on_match_matches; v_other uuid; v_status text;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_decision not in ('accepted','declined') then
    raise exception 'BAD_DECISION';
  end if;
  select * into m from public.on_match_matches where id = p_match_id for update;
  if not found or (m.post_owner <> auth.uid() and m.profile_owner <> auth.uid()) then
    raise exception 'NOT_PARTICIPANT';
  end if;
  if m.status in ('ended','blocked','declined') then
    raise exception 'MATCH_CLOSED';
  end if;
  if m.post_owner = auth.uid() then
    m.post_owner_decision := p_decision; v_other := m.profile_owner;
  else
    m.profile_owner_decision := p_decision; v_other := m.post_owner;
  end if;
  v_status := case
    when m.post_owner_decision = 'declined'
      or m.profile_owner_decision = 'declined' then 'declined'
    when m.post_owner_decision = 'accepted'
     and m.profile_owner_decision = 'accepted' then 'accepted'
    else 'pending' end;
  update public.on_match_matches set
    post_owner_decision = m.post_owner_decision,
    profile_owner_decision = m.profile_owner_decision,
    status = v_status, updated_at = now()
   where id = p_match_id;
  if v_status = 'accepted' then
    perform public.on_match_notify(v_other, 'match_accepted',
      'ההתאמה אושרה הדדית', 'אפשר לפתוח שיחה פרטית ב-MATCH', p_match_id);
    perform public.on_match_notify(auth.uid(), 'match_accepted',
      'ההתאמה אושרה הדדית', 'אפשר לפתוח שיחה פרטית ב-MATCH', p_match_id);
  elsif p_decision = 'accepted' then
    perform public.on_match_notify(v_other, 'match_approved_one_side',
      'הצד השני אישר התאמה', 'ממתין לאישור שלך ב-MATCH', p_match_id);
  end if;
  return v_status;
end $$;

create function public.on_match_send_message(
  p_match_id uuid, p_body text)
returns uuid language plpgsql security definer set search_path = public as $$
declare m public.on_match_matches; v_id uuid; v_other uuid; v_recent int;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into m from public.on_match_matches where id = p_match_id;
  if not found or (m.post_owner <> auth.uid() and m.profile_owner <> auth.uid()) then
    raise exception 'NOT_PARTICIPANT';
  end if;
  if m.status <> 'accepted'
     or m.post_owner_decision <> 'accepted'
     or m.profile_owner_decision <> 'accepted' then
    raise exception 'CHAT_NOT_OPEN';
  end if;
  if exists (select 1 from public.on_match_blocks b
              where (b.blocker_id = m.post_owner and b.blocked_id = m.profile_owner)
                 or (b.blocker_id = m.profile_owner and b.blocked_id = m.post_owner)) then
    raise exception 'BLOCKED';
  end if;
  select count(*) into v_recent from public.on_match_messages
   where sender_id = auth.uid() and created_at > now() - interval '1 hour';
  if v_recent >= 60 then raise exception 'RATE_LIMIT'; end if;
  insert into public.on_match_messages (match_id, sender_id, body)
  values (p_match_id, auth.uid(), trim(p_body)) returning id into v_id;
  v_other := case when m.post_owner = auth.uid()
    then m.profile_owner else m.post_owner end;
  perform public.on_match_notify(v_other, 'new_message',
    'הודעה חדשה ב-MATCH', left(trim(p_body), 120), p_match_id);
  return v_id;
end $$;

create function public.on_match_messages_list(p_match_id uuid)
returns setof public.on_match_messages
language plpgsql security definer set search_path = public as $$
declare m public.on_match_matches;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into m from public.on_match_matches where id = p_match_id;
  if not found or (m.post_owner <> auth.uid() and m.profile_owner <> auth.uid()) then
    raise exception 'NOT_PARTICIPANT';
  end if;
  -- Same read rule as the direct RLS policy (NO-GO fix 4).
  if m.status not in ('accepted','ended')
     or m.post_owner_decision <> 'accepted'
     or m.profile_owner_decision <> 'accepted' then
    raise exception 'CHAT_NOT_OPEN';
  end if;
  return query select * from public.on_match_messages
    where match_id = p_match_id order by created_at;
end $$;

create function public.on_match_end(p_match_id uuid)
returns text language plpgsql security definer set search_path = public as $$
declare m public.on_match_matches;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into m from public.on_match_matches where id = p_match_id for update;
  if not found or (m.post_owner <> auth.uid() and m.profile_owner <> auth.uid()) then
    raise exception 'NOT_PARTICIPANT';
  end if;
  update public.on_match_matches set status = 'ended', updated_at = now()
   where id = p_match_id;
  return 'ended';
end $$;

create function public.on_match_block(
  p_match_id uuid, p_reason text)
returns text language plpgsql security definer set search_path = public as $$
declare m public.on_match_matches; v_other uuid;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into m from public.on_match_matches where id = p_match_id for update;
  if not found or (m.post_owner <> auth.uid() and m.profile_owner <> auth.uid()) then
    raise exception 'NOT_PARTICIPANT';
  end if;
  v_other := case when m.post_owner = auth.uid()
    then m.profile_owner else m.post_owner end;
  insert into public.on_match_blocks (blocker_id, blocked_id, reason)
  values (auth.uid(), v_other, coalesce(p_reason, ''))
  on conflict (blocker_id, blocked_id) do nothing;
  update public.on_match_matches set status = 'blocked', updated_at = now()
   where id = p_match_id;
  return 'blocked';
end $$;

create function public.on_match_report(
  p_match_id uuid, p_reason text)
returns uuid language plpgsql security definer set search_path = public as $$
declare m public.on_match_matches; v_other uuid; v_id uuid;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into m from public.on_match_matches where id = p_match_id;
  if not found or (m.post_owner <> auth.uid() and m.profile_owner <> auth.uid()) then
    raise exception 'NOT_PARTICIPANT';
  end if;
  v_other := case when m.post_owner = auth.uid()
    then m.profile_owner else m.post_owner end;
  insert into public.on_match_reports (reporter_id, reported_id, match_id, reason)
  values (auth.uid(), v_other, p_match_id, coalesce(p_reason, ''))
  returning id into v_id;
  return v_id;
end $$;

create function public.on_match_mark_notifications_read()
returns int language plpgsql security definer set search_path = public as $$
declare v_n int;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  update public.on_match_notifications set is_read = true
   where user_id = auth.uid() and not is_read;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

-- Internal helpers are not callable by clients.
revoke all on function public.on_match_score(
  public.on_match_posts, public.on_match_profiles) from public, anon, authenticated;
revoke all on function public.on_match_notify(uuid, text, text, text, uuid)
  from public, anon, authenticated;
revoke all on function public.on_match_run_for_post(uuid, int)
  from public, anon, authenticated;

revoke all on function public.on_match_upsert_profile(
  text, text, text, text[], int, text, text, text, text, text, text, text)
  from public, anon;
revoke all on function public.on_match_upsert_post(
  uuid, text, text, text, text[], int, text, text, text, text, text, text)
  from public, anon;
revoke all on function public.on_match_candidates(uuid) from public, anon;
revoke all on function public.on_match_opportunities() from public, anon;
revoke all on function public.on_match_my() from public, anon;
revoke all on function public.on_match_decide(uuid, text) from public, anon;
revoke all on function public.on_match_send_message(uuid, text) from public, anon;
revoke all on function public.on_match_messages_list(uuid) from public, anon;
revoke all on function public.on_match_end(uuid) from public, anon;
revoke all on function public.on_match_block(uuid, text) from public, anon;
revoke all on function public.on_match_report(uuid, text) from public, anon;
revoke all on function public.on_match_mark_notifications_read() from public, anon;

grant execute on function public.on_match_upsert_profile(
  text, text, text, text[], int, text, text, text, text, text, text, text)
  to authenticated;
grant execute on function public.on_match_upsert_post(
  uuid, text, text, text, text[], int, text, text, text, text, text, text)
  to authenticated;
grant execute on function public.on_match_candidates(uuid) to authenticated;
grant execute on function public.on_match_opportunities() to authenticated;
grant execute on function public.on_match_my() to authenticated;
grant execute on function public.on_match_decide(uuid, text) to authenticated;
grant execute on function public.on_match_send_message(uuid, text) to authenticated;
grant execute on function public.on_match_messages_list(uuid) to authenticated;
grant execute on function public.on_match_end(uuid) to authenticated;
grant execute on function public.on_match_block(uuid, text) to authenticated;
grant execute on function public.on_match_report(uuid, text) to authenticated;
grant execute on function public.on_match_mark_notifications_read() to authenticated;

-- ---------- provenance stamps (NO-GO fix 1) ----------
-- ROLLBACK-ADDENDUM-19.sql refuses to drop any object that does not
-- carry this exact marker, so it can only ever remove objects this
-- migration created.
comment on table public.on_match_profiles is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on table public.on_match_posts is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on table public.on_match_matches is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on table public.on_match_messages is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on table public.on_match_blocks is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on table public.on_match_reports is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on table public.on_match_notifications is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_score(
  public.on_match_posts, public.on_match_profiles) is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_notify(uuid, text, text, text, uuid) is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_run_for_post(uuid, int) is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_upsert_profile(
  text, text, text, text[], int, text, text, text, text, text, text, text) is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_upsert_post(
  uuid, text, text, text, text[], int, text, text, text, text, text, text) is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_candidates(uuid) is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_opportunities() is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_my() is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_decide(uuid, text) is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_send_message(uuid, text) is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_messages_list(uuid) is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_end(uuid) is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_block(uuid, text) is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_report(uuid, text) is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';
comment on function public.on_match_mark_notifications_read() is
  'OPEN-NOW-ADDENDUM-19-MATCH-v4 created 2026-12-31';

-- ---------- proof + schema-cache reload ----------
select 'match_tables' as check_name,
       string_agg(tablename, ', ' order by tablename) as result
  from pg_tables
 where schemaname = 'public' and tablename like 'on_match%';
-- expect 7 tables: blocks, matches, messages, notifications, posts,
-- profiles, reports

select 'match_functions' as check_name,
       string_agg(proname, ', ' order by proname) as result
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and proname like 'on_match%';
-- expect 15 functions (12 client RPCs + score/notify/run helpers)

select 'match_anon_grants' as check_name,
       coalesce(string_agg(table_name || ':' || privilege_type, ', '), 'none')
         as result
  from information_schema.role_table_grants
 where grantee = 'anon' and table_schema = 'public'
   and table_name like 'on_match%';
-- expect: none

select 'match_provenance_markers' as check_name,
       (select count(*) from pg_class c
          join pg_namespace n on n.oid = c.relnamespace
         where n.nspname = 'public' and c.relkind = 'r'
           and c.relname like 'on\_match%'
           and obj_description(c.oid, 'pg_class')
               like 'OPEN-NOW-ADDENDUM-19-MATCH-v4%')
       || ' tables, ' ||
       (select count(*) from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public' and p.proname like 'on\_match%'
           and obj_description(p.oid, 'pg_proc')
               like 'OPEN-NOW-ADDENDUM-19-MATCH-v4%')
       || ' functions' as result;
-- expect: 7 tables, 15 functions

notify pgrst, 'reload schema';

commit;
