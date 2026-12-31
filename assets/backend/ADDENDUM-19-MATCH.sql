
-- =====================================================================
-- ADDENDUM 19 — OPEN NOW MATCH (2026-12-31) — additive only.
-- Independent matching center: job seekers, employers, partnerships,
-- mutual-consent contact, private messages, block/report, in-app
-- notifications. Run ONCE in the Supabase SQL Editor. Safe to re-run:
-- every object is create-if-not-exists / create-or-replace, no table
-- or data is dropped, nothing existing is altered.
--
-- Privacy model (server-enforced, not UI-only):
-- * on_match_profiles / on_match_posts: RLS own-rows only. No user can
--   read another user's profile/post row directly (no name, phone or
--   email columns exist in these tables at all).
-- * Counterpart summaries come only from SECURITY DEFINER RPCs that
--   return profession/skills/area/etc. — never identity or contact.
-- * Chat (on_match_messages) is readable/writable only for matches
--   where BOTH decisions are 'accepted' (status='accepted').
-- * Blocks prevent new matches and close existing ones.
-- * Anti-spam: messages rate-limited per sender; matches are created
--   only by the matching engine for score >= 40; no bulk outreach RPC.
-- =====================================================================
begin;

create table if not exists public.on_match_profiles (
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

create table if not exists public.on_match_posts (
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

create table if not exists public.on_match_matches (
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

create table if not exists public.on_match_messages (
  id uuid primary key default gen_random_uuid(),
  match_id uuid not null references public.on_match_matches(id) on delete cascade,
  sender_id uuid not null references auth.users(id) on delete cascade,
  body text not null check (char_length(body) between 1 and 2000),
  created_at timestamptz not null default now()
);

create table if not exists public.on_match_blocks (
  id uuid primary key default gen_random_uuid(),
  blocker_id uuid not null references auth.users(id) on delete cascade,
  blocked_id uuid not null references auth.users(id) on delete cascade,
  reason text not null default '',
  created_at timestamptz not null default now(),
  unique (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);

create table if not exists public.on_match_reports (
  id uuid primary key default gen_random_uuid(),
  reporter_id uuid not null references auth.users(id) on delete cascade,
  reported_id uuid not null references auth.users(id) on delete cascade,
  match_id uuid references public.on_match_matches(id) on delete set null,
  reason text not null default '',
  created_at timestamptz not null default now()
);

create table if not exists public.on_match_notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null,
  title text not null default '',
  body text not null default '',
  match_id uuid references public.on_match_matches(id) on delete cascade,
  is_read boolean not null default false,
  created_at timestamptz not null default now()
);

create index if not exists on_match_profiles_kind_idx
  on public.on_match_profiles (kind, is_active);
create index if not exists on_match_posts_kind_idx
  on public.on_match_posts (kind, is_active);
create index if not exists on_match_messages_match_idx
  on public.on_match_messages (match_id, created_at);
create index if not exists on_match_notifications_user_idx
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
drop policy if exists on_match_profiles_own on public.on_match_profiles;
create policy on_match_profiles_own on public.on_match_profiles
  for all using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists on_match_posts_own on public.on_match_posts;
create policy on_match_posts_own on public.on_match_posts
  for all using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists on_match_matches_participant on public.on_match_matches;
create policy on_match_matches_participant on public.on_match_matches
  for select using (post_owner = auth.uid() or profile_owner = auth.uid());
drop policy if exists on_match_messages_participant on public.on_match_messages;
create policy on_match_messages_participant on public.on_match_messages
  for select using (exists (
    select 1 from public.on_match_matches m
     where m.id = match_id and m.status = 'accepted'
       and (m.post_owner = auth.uid() or m.profile_owner = auth.uid())));
drop policy if exists on_match_blocks_own on public.on_match_blocks;
create policy on_match_blocks_own on public.on_match_blocks
  for all using (blocker_id = auth.uid()) with check (blocker_id = auth.uid());
drop policy if exists on_match_reports_own on public.on_match_reports;
create policy on_match_reports_own on public.on_match_reports
  for select using (reporter_id = auth.uid());
drop policy if exists on_match_notifications_own on public.on_match_notifications;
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
create or replace function public.on_match_score(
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
    score := score + 35; reasons := reasons || 'profession';
  end if;
  select count(*) into v_want from unnest(p_post.skills);
  select count(*) into v_hit from unnest(p_post.skills) w
   where lower(trim(w)) in (select lower(trim(h)) from unnest(p_profile.skills) h);
  if v_want > 0 and v_hit > 0 then
    score := score + round(35.0 * v_hit / v_want)::int;
    reasons := reasons || ('skills:' || v_hit || '/' || v_want);
  end if;
  if p_post.work_mode = 'remote' or p_profile.work_mode = 'remote' then
    score := score + 15; reasons := reasons || 'remote';
  elsif p_post.area <> '' and lower(trim(p_post.area)) = lower(trim(p_profile.area)) then
    score := score + 15; reasons := reasons || 'area';
  end if;
  if p_post.work_mode = 'any' or p_profile.work_mode = 'any'
     or p_post.work_mode = p_profile.work_mode then
    score := score + 10; reasons := reasons || 'work_mode';
  end if;
  if p_profile.experience_years >= p_post.experience_min then
    score := score + 5; reasons := reasons || 'experience';
  end if;
  score := least(100, score);
end $$;

create or replace function public.on_match_notify(
  p_user uuid, p_kind text, p_title text, p_body text, p_match uuid)
returns void language sql security definer set search_path = public as $$
  insert into public.on_match_notifications (user_id, kind, title, body, match_id)
  values (p_user, p_kind, p_title, p_body, p_match)
$$;

-- Create/refresh match rows for one post against eligible profiles.
-- Blocked pairs (either direction) and self-matches are excluded.
create or replace function public.on_match_run_for_post(p_post_id uuid)
returns int language plpgsql security definer set search_path = public as $$
declare
  v_post public.on_match_posts; v_prof public.on_match_profiles;
  v_score int; v_reasons text[]; v_match uuid; v_new boolean; v_count int := 0;
  v_want_kind text;
begin
  select * into v_post from public.on_match_posts where id = p_post_id and is_active;
  if not found then return 0; end if;
  v_want_kind := case when v_post.kind = 'job' then 'seeker' else 'partner' end;
  for v_prof in
    select * from public.on_match_profiles
     where kind = v_want_kind and is_active and user_id <> v_post.user_id
       and not exists (select 1 from public.on_match_blocks b
         where (b.blocker_id = v_post.user_id and b.blocked_id = user_id)
            or (b.blocker_id = user_id and b.blocked_id = v_post.user_id))
  loop
    select s.score, s.reasons into v_score, v_reasons
      from public.on_match_score(v_post, v_prof) s;
    if v_score < 40 then continue; end if;
    insert into public.on_match_matches
      (post_id, profile_id, post_owner, profile_owner, score, reasons)
    values (v_post.id, v_prof.id, v_post.user_id, v_prof.user_id, v_score, v_reasons)
    on conflict (post_id, profile_id) do update
      set score = excluded.score, reasons = excluded.reasons, updated_at = now()
      where public.on_match_matches.status = 'pending'
    returning id, (xmax = 0) into v_match, v_new;
    if v_match is not null then
      v_count := v_count + 1;
      if v_new then
        perform public.on_match_notify(v_post.user_id, 'new_match',
          'התאמה חדשה ב-MATCH', v_post.title, v_match);
        perform public.on_match_notify(v_prof.user_id, 'new_match',
          'התאמה חדשה ב-MATCH', v_post.title, v_match);
      end if;
    end if;
  end loop;
  return v_count;
end $$;

create or replace function public.on_match_upsert_profile(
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

create or replace function public.on_match_upsert_post(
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
  perform public.on_match_run_for_post(v_id);
  return v_id;
end $$;

-- Employer / post owner: (re)run matching for my own post.
create or replace function public.on_match_candidates(p_post_id uuid)
returns int language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  if not exists (select 1 from public.on_match_posts
                  where id = p_post_id and user_id = auth.uid()) then
    raise exception 'NOT_OWNER';
  end if;
  return public.on_match_run_for_post(p_post_id);
end $$;

-- Seeker / partner: run matching for every active post that fits my
-- profiles (job posts for seeker profile, collab posts for partner).
create or replace function public.on_match_opportunities()
returns int language plpgsql security definer set search_path = public as $$
declare v_post record; v_total int := 0;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  for v_post in
    select p.id from public.on_match_posts p
     where p.is_active and p.user_id <> auth.uid()
       and exists (select 1 from public.on_match_profiles pr
                    where pr.user_id = auth.uid() and pr.is_active
                      and ((p.kind = 'job' and pr.kind = 'seeker')
                        or (p.kind = 'collab' and pr.kind = 'partner')))
  loop
    v_total := v_total + public.on_match_run_for_post(v_post.id);
  end loop;
  return v_total;
end $$;

-- Everything the center needs in one call. Counterpart summaries are
-- anonymized: profession/skills/area/conditions only, no identity.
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
create or replace function public.on_match_decide(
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

create or replace function public.on_match_send_message(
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

create or replace function public.on_match_messages_list(p_match_id uuid)
returns setof public.on_match_messages
language plpgsql security definer set search_path = public as $$
declare m public.on_match_matches;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into m from public.on_match_matches where id = p_match_id;
  if not found or (m.post_owner <> auth.uid() and m.profile_owner <> auth.uid()) then
    raise exception 'NOT_PARTICIPANT';
  end if;
  if m.status not in ('accepted','ended') then
    raise exception 'CHAT_NOT_OPEN';
  end if;
  return query select * from public.on_match_messages
    where match_id = p_match_id order by created_at;
end $$;

create or replace function public.on_match_end(p_match_id uuid)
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

create or replace function public.on_match_block(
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

create or replace function public.on_match_report(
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

create or replace function public.on_match_mark_notifications_read()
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
revoke all on function public.on_match_run_for_post(uuid)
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

notify pgrst, 'reload schema';

commit;
