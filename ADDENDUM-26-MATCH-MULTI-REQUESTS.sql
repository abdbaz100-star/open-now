-- =====================================================================
-- ADDENDUM 26 — MATCH: several requests per person (2026-12-31,
-- client v111)
-- Owner request: "אם מישהו רוצה לפרסם כנהג וגם כפועל וגם כמפעיל
-- רמפה איך יעשה. צריך במקום הפרופיל שלי יהיה רשום מחפש עבודה
-- בתור: וכל בקשה תופיע בסרגל. אם תהיה התאמה מבעל עסק הסרגל הזה
-- יהיה לו סימן מהבהב. בשני החשבונות."
--
-- Until now a job seeker had exactly ONE profile row
-- (unique (user_id, kind) on on_match_profiles), so publishing a
-- second request silently overwrote the first and it appeared
-- nowhere. This addendum:
--   1. drops that unique constraint — a seeker may now hold
--      several 'seeker' request rows (נהג / פועל / מפעיל רמפה…),
--      each matched independently (the matching engine already
--      iterates every profile row; matches stay unique per
--      (post_id, profile_id), so each request gets its own
--      matches and its own chats);
--   2. adds on_match_add_profile(p_id, …): p_id null = publish a
--      NEW request row, p_id set = edit that own row only;
--   3. adds on_match_delete_profile(p_id) /
--      on_match_delete_post(p_id): delete ONE own request/job
--      (its matches/messages cascade, as with account deletion).
-- The old on_match_upsert_profile is left untouched: client v111
-- falls back to it for the first/only request until this runs,
-- and refuses to overwrite an existing request with a new one.
-- Business job posts were already unlimited; only delete is new
-- on that side. Run ONCE in the Supabase SQL Editor (owner
-- approval). Safe to re-run. NOT deployed by the client build.
-- =====================================================================
begin;

-- 1. One person, several seeker requests: drop unique(user_id, kind).
do $$
declare v_name text;
begin
  select conname into v_name
    from pg_constraint
   where conrelid = 'public.on_match_profiles'::regclass
     and contype = 'u'
     and pg_get_constraintdef(oid) ilike '%(user_id, kind)%';
  if v_name is not null then
    execute format('alter table public.on_match_profiles '
                   'drop constraint %I', v_name);
  end if;
end $$;

create index if not exists on_match_profiles_user_kind_idx
  on public.on_match_profiles (user_id, kind, created_at);

-- 2. Publish a new request row, or edit one own row by id.
create or replace function public.on_match_add_profile(
  p_id uuid, p_kind text, p_title text, p_profession text,
  p_skills text[], p_experience_years int, p_education text,
  p_certifications text, p_area text, p_work_mode text,
  p_availability text, p_conditions text, p_seeking text)
returns uuid language plpgsql security definer
set search_path = public as $$
declare v_id uuid; v_count int;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_kind <> 'seeker' then raise exception 'KIND_NOT_ALLOWED'; end if;
  if p_id is not null then
    update public.on_match_profiles set
      title = p_title, profession = p_profession,
      skills = coalesce(p_skills, '{}'),
      experience_years = coalesce(p_experience_years, 0),
      education = coalesce(p_education, ''),
      certifications = coalesce(p_certifications, ''),
      area = coalesce(p_area, ''),
      work_mode = coalesce(p_work_mode, 'any'),
      availability = coalesce(p_availability, ''),
      conditions = coalesce(p_conditions, ''),
      seeking = coalesce(p_seeking, ''),
      is_active = true, updated_at = now()
     where id = p_id and user_id = auth.uid() and kind = 'seeker'
    returning id into v_id;
    if v_id is null then raise exception 'NOT_OWNER'; end if;
  else
    -- Anti-spam ceiling: at most 10 active requests per seeker.
    select count(*) into v_count from public.on_match_profiles
     where user_id = auth.uid() and kind = 'seeker' and is_active;
    if v_count >= 10 then raise exception 'REQUEST_LIMIT'; end if;
    insert into public.on_match_profiles
      (user_id, kind, title, profession, skills, experience_years,
       education, certifications, area, work_mode, availability,
       conditions, seeking, is_active)
    values (auth.uid(), 'seeker', p_title, p_profession,
       coalesce(p_skills, '{}'), coalesce(p_experience_years, 0),
       coalesce(p_education, ''), coalesce(p_certifications, ''),
       coalesce(p_area, ''), coalesce(p_work_mode, 'any'),
       coalesce(p_availability, ''), coalesce(p_conditions, ''),
       coalesce(p_seeking, ''), true)
    returning id into v_id;
  end if;
  return v_id;
end $$;

-- 3a. Delete ONE own seeker request (matches/messages cascade).
create or replace function public.on_match_delete_profile(p_id uuid)
returns boolean language plpgsql security definer
set search_path = public as $$
declare v_n int;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  delete from public.on_match_profiles
   where id = p_id and user_id = auth.uid() and kind = 'seeker';
  get diagnostics v_n = row_count;
  if v_n = 0 then raise exception 'NOT_OWNER'; end if;
  return true;
end $$;

-- 3b. Delete ONE own job post (matches/messages cascade).
create or replace function public.on_match_delete_post(p_id uuid)
returns boolean language plpgsql security definer
set search_path = public as $$
declare v_n int;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  delete from public.on_match_posts
   where id = p_id and user_id = auth.uid() and kind = 'job';
  get diagnostics v_n = row_count;
  if v_n = 0 then raise exception 'NOT_OWNER'; end if;
  return true;
end $$;

revoke all on function public.on_match_add_profile(
  uuid, text, text, text, text[], int, text, text, text, text,
  text, text, text) from public, anon;
revoke all on function public.on_match_delete_profile(uuid)
  from public, anon;
revoke all on function public.on_match_delete_post(uuid)
  from public, anon;
grant execute on function public.on_match_add_profile(
  uuid, text, text, text, text[], int, text, text, text, text,
  text, text, text) to authenticated;
grant execute on function public.on_match_delete_profile(uuid)
  to authenticated;
grant execute on function public.on_match_delete_post(uuid)
  to authenticated;

comment on function public.on_match_add_profile(
  uuid, text, text, text, text[], int, text, text, text, text,
  text, text, text) is
  'OPEN-NOW-ADDENDUM-26-MATCH-MULTI-REQUESTS created 2026-12-31';
comment on function public.on_match_delete_profile(uuid) is
  'OPEN-NOW-ADDENDUM-26-MATCH-MULTI-REQUESTS created 2026-12-31';
comment on function public.on_match_delete_post(uuid) is
  'OPEN-NOW-ADDENDUM-26-MATCH-MULTI-REQUESTS created 2026-12-31';

commit;

-- Verify (read-only, as a signed-in seeker via the app):
-- 1. MATCH > מחפש עבודה בתור: publish נהג, then בקשה נוספת פועל,
--    then מפעיל רמפה — three separate bars, none overwrites.
-- 2. A business publishing a matching job makes only that bar
--    blink "התאמה חדשה"; tapping it opens the match/chat.
-- 3. Pencil on a bar edits only that request; מחיקת הבקשה
--    (two taps) removes only that bar.
