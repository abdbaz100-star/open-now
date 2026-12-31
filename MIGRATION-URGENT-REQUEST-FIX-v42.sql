-- ============================================================================
-- OPEN NOW — MIGRATION v42: URGENT REQUEST EXPIRED-OFFER + HISTORY FIX
-- File: assets/backend/MIGRATION-URGENT-REQUEST-FIX-v42.sql
-- (identical copy appended to schema.sql as ADDENDUM 18)
-- Date: 2026-12-31. Base: existing project (open-now-code 20261231-072847,
-- v41 migration + v61 client). Focused fix only. Nothing deleted: no
-- service, category, screen, business or data removed; no charge or
-- real-world action is performed by this file.
--
-- THE TWO FIXES
-- 1. on_urgent_respond_offer: in v41 an expired offer was UPDATEd to
--    status='expired' and then `raise exception 'OFFER_EXPIRED'` —
--    the raise aborts the transaction, so PostgreSQL ROLLED BACK the
--    update and the offer stayed 'pending' forever. v42 persists the
--    expiry (offer row + history + audit) and RETURNS the still-open
--    request instead of raising; the client sees accept was requested
--    but the returned status is not 'confirmed' and shows the
--    "offer expired" message. Same for declining an expired offer.
-- 2. on_urgent_set_status: history from_status is the REAL previous
--    status, captured into v_from BEFORE the update (never NULL, never
--    the new status). v42 also writes the real previous status in
--    every other urgent history row (offer/decline/respond/expand)
--    instead of a hardcoded 'open', and cancelling a request now
--    withdraws its pending/accepted offers atomically.
--
-- SUPERSET: like v41, one run deploys the whole urgent system with
-- all v41 security fixes plus the guest gate, whether or not
-- ADDENDUM 9/10/14/16/17 or the v41 file ran before. One transaction,
-- additive, idempotent, re-runnable; deletes no request/business/
-- account/data. Final SELECTs print proof (incl. two v42 function-
-- definition checks); schema cache reloaded (notify pgrst).
-- Automated checks: assets/backend/URGENT-V42-AUTOTESTS.mjs (static,
-- run anywhere) and assets/backend/URGENT-V42-SERVER-TESTS.sql
-- (transactional, rolls back, run in SQL Editor after this file).
--
-- SECURITY MODEL (server-enforced, never UI hiding) — unchanged v41:
-- * Full request row (address/phone/exact GPS): customer, CHOSEN pro,
--   admin only (RLS). Other pros get only the sanitized
--   on_urgent_nearby() copy (no address/phone/coords/notes/photo
--   paths; photo COUNT only) and only when category/pro-label +
--   explicit urgent mode + both radii match, request open+unexpired,
--   not declined, not their own request.
-- * Photos: private bucket (forced public=false, size/mime caps).
--   Direct object URL and signed-URL creation both go through storage
--   RLS -> on_urgent_photo_allowed(): customer, chosen pro, admin, or
--   a member of a business that MATCHES (category+radius+active) an
--   open unexpired request it has not declined. Anon: nothing.
--   Photo paths are handed out only on demand by
--   on_urgent_photo_paths() after the same validation.
-- * Decline: business exists+active, belongs to caller (member),
--   matches category+radius, request open+unexpired, not own request;
--   repeat decline is idempotent (no duplicate history); a pending
--   offer is withdrawn atomically. Nobody acts for another business.
-- * Offers: one live offer per business (unique), identical re-send
--   is idempotent, offers expire (least of request expiry, +2h);
--   accepting an expired offer persists status='expired' (v42) and
--   never confirms; accepting after request expiry is refused.
-- * Create: idempotency key unique per customer (retry = same row).
-- * Writes only via security-definer RPCs (authenticated); direct
--   INSERT/UPDATE/DELETE revoked, anon revoked entirely. Realtime
--   publication keeps RLS, so only authorized rows are pushed.
-- * Business model unchanged: customers free, pros fixed monthly
--   subscription, no commission on service orders. No payment
--   provider is connected; nothing here charges anyone.
--
-- NOT production-ready until: this file ran successfully, the proof
-- SELECTs match expectations, URGENT-V42-SERVER-TESTS.sql passes and
-- the two-account tests in URGENT-V42-TESTS.md pass on the live
-- project + iPhone Safari. READY FOR VALIDATION only.
-- ============================================================================
begin;

-- private attachment bucket + own-folder upload policy (same definitions
-- as the base schema / ADDENDUM 3; recreated so urgent photos work even
-- if those sections were only partially run)
insert into storage.buckets (id, name, public)
values ('on-attachments','on-attachments', false)
on conflict (id) do nothing;
-- v41: force private even if the bucket already existed public, and cap
-- size/types server-side (client caps are only UX). 25MB = video cap.
update storage.buckets
   set public = false,
       file_size_limit = 26214400,
       allowed_mime_types = array['image/jpeg','image/png','image/webp',
         'image/gif','image/heic','image/heif','video/mp4',
         'video/quicktime','video/webm']
 where id = 'on-attachments';
drop policy if exists on_attachments_own_folder on storage.objects;
drop policy if exists on_attachments_own_select on storage.objects;
create policy on_attachments_own_select on storage.objects
  for select to authenticated
  using (bucket_id = 'on-attachments'
         and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists on_attachments_own_insert on storage.objects;
create policy on_attachments_own_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'on-attachments'
         and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists on_attachments_own_update on storage.objects;
create policy on_attachments_own_update on storage.objects
  for update to authenticated
  using (bucket_id = 'on-attachments'
         and (storage.foldername(name))[1] = auth.uid()::text)
  with check (bucket_id = 'on-attachments'
         and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists on_attachments_own_delete on storage.objects;
create policy on_attachments_own_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'on-attachments'
         and (storage.foldername(name))[1] = auth.uid()::text);

-- business location + urgent availability (owner-editable via existing
-- on_businesses update RLS; lifecycle/verification stay guard-protected)
alter table public.on_businesses
  add column if not exists lat double precision,
  add column if not exists lon double precision,
  add column if not exists urgent_enabled boolean not null default false,
  add column if not exists urgent_radius_km int not null default 50,
  add column if not exists delivery_modes jsonb not null default '[]'::jsonb;
alter table public.on_services
  add column if not exists delivery_modes jsonb;
do $$ begin
  alter table public.on_businesses
    add constraint on_businesses_urgent_radius_check
    check (urgent_radius_km in (5,10,20,30,50));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.on_businesses
    add constraint on_businesses_latlon_check
    check ((lat is null and lon is null)
           or (lat between -90 and 90 and lon between -180 and 180));
exception when duplicate_object then null; end $$;

-- haversine distance in km
create or replace function public.on_distance_km(
  lat1 double precision, lon1 double precision,
  lat2 double precision, lon2 double precision)
returns double precision language sql immutable as $$
  select 6371 * 2 * asin(sqrt(
    power(sin(radians(lat2-lat1)/2),2)
    + cos(radians(lat1)) * cos(radians(lat2))
      * power(sin(radians(lon2-lon1)/2),2)))
$$;

-- city-center fallback when a business has no saved GPS yet (approximate,
-- same centers the client uses; exact GPS always wins when saved)
create or replace function public.on_city_coords(p_city text)
returns table(lat double precision, lon double precision)
language sql immutable as $$
  select c.lat, c.lon from (values
    ('tel-sheva',31.246,34.855),('beersheba',31.252,34.791),
    ('rahat',31.392,34.754),('dimona',31.070,35.033),
    ('arad',31.258,35.214),('ashkelon',31.668,34.574),
    ('jerusalem',31.768,35.214),('telaviv',32.085,34.782),
    ('haifa',32.794,34.989),('eilat',29.557,34.951),
    ('dubai',25.205,55.271),('london',51.507,-0.128),
    ('nyc',40.713,-74.006)) as c(id,lat,lon)
  where c.id = p_city
$$;

create table if not exists public.on_urgent_requests (
  id              uuid primary key default gen_random_uuid(),
  code            text not null unique,
  customer_id     uuid not null references public.on_profiles(id) on delete cascade,
  category        text not null,
  pro_label       text not null default '',
  description     text not null check (char_length(description) between 1 and 500),
  notes           text not null default '',
  address_text    text not null default '',   -- private: RLS below
  city            text not null default '',
  lat             double precision not null check (lat between -90 and 90),
  lon             double precision not null check (lon between -180 and 180),
  radius_km       int not null default 5 check (radius_km in (5,10,20,30,50)),
  photo_paths     text[] not null default '{}', -- private bucket on-attachments
  customer_name   text not null default '',   -- private: RLS below
  customer_phone  text not null default '',   -- private: RLS below
  status          text not null default 'open'
                  check (status in ('open','confirmed','on_the_way',
                                    'arrived','completed','cancelled','expired')),
  chosen_business_id uuid references public.on_businesses(id) on delete set null,
  agreed_price_agorot bigint check (agreed_price_agorot is null or agreed_price_agorot >= 0),
  eta_minutes     int check (eta_minutes is null or eta_minutes > 0),
  idempotency_key text not null,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  expires_at      timestamptz not null default (now() + interval '6 hours'),
  unique (customer_id, idempotency_key)
);
alter table public.on_urgent_requests
  add column if not exists pro_label text not null default '';
create index if not exists on_urgent_requests_open
  on public.on_urgent_requests (status, category, created_at desc);
create index if not exists on_urgent_requests_customer
  on public.on_urgent_requests (customer_id, created_at desc);
create index if not exists on_urgent_requests_chosen
  on public.on_urgent_requests (chosen_business_id, status);

create table if not exists public.on_urgent_offers (
  id            uuid primary key default gen_random_uuid(),
  request_id    uuid not null references public.on_urgent_requests(id) on delete cascade,
  business_id   uuid not null references public.on_businesses(id) on delete cascade,
  price_agorot  bigint not null check (price_agorot >= 0),
  eta_minutes   int not null check (eta_minutes > 0),
  note          text not null default '',
  status        text not null default 'pending'
                check (status in ('pending','accepted','declined',
                                  'superseded','withdrawn','expired')),
  expires_at    timestamptz,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  unique (request_id, business_id)  -- one live offer per pro; re-offer updates it
);
create index if not exists on_urgent_offers_request
  on public.on_urgent_offers (request_id, status);
-- v41/v42 on an already-deployed offers table: add expiry + widen status
alter table public.on_urgent_offers
  add column if not exists expires_at timestamptz;
alter table public.on_urgent_offers
  drop constraint if exists on_urgent_offers_status_check;
alter table public.on_urgent_offers
  add constraint on_urgent_offers_status_check
  check (status in ('pending','accepted','declined',
                    'superseded','withdrawn','expired'));
update public.on_urgent_offers o
   set expires_at = least(r.expires_at, o.created_at + interval '2 hours')
  from public.on_urgent_requests r
 where r.id = o.request_id and o.expires_at is null;

create table if not exists public.on_urgent_declines (
  request_id  uuid not null references public.on_urgent_requests(id) on delete cascade,
  business_id uuid not null references public.on_businesses(id) on delete cascade,
  created_at  timestamptz not null default now(),
  primary key (request_id, business_id)
);

create table if not exists public.on_urgent_history (
  id         bigint generated always as identity primary key,
  request_id uuid not null references public.on_urgent_requests(id) on delete cascade,
  actor_id   uuid references public.on_profiles(id) on delete set null,
  from_status text,
  to_status  text not null,
  created_at timestamptz not null default now()
);
create index if not exists on_urgent_history_request
  on public.on_urgent_history (request_id, id);

-- does this business match this urgent request right now?
-- ALL must hold: explicit urgent opt-in (urgent_enabled AND the 'urgent'
-- delivery mode on the business or on a matching active service),
-- category match (business category, an active service category, or an
-- active service whose name is the requested pro label), not
-- draft/suspended/rejected, and distance within BOTH radii.
create or replace function public.on_urgent_business_matches(
  p_req public.on_urgent_requests, p_biz public.on_businesses)
returns boolean language plpgsql stable security definer
set search_path = public as $$
declare
  v_lat double precision; v_lon double precision; v_dist double precision;
begin
  if not p_biz.urgent_enabled then return false; end if;
  if p_biz.lifecycle_status in ('draft','suspended') then return false; end if;
  if p_biz.verification = 'rejected' then return false; end if;
  if not (
    (p_biz.category = p_req.category
     and coalesce(p_biz.delivery_modes,'[]'::jsonb) @> '["urgent"]'::jsonb)
    or exists (
      select 1 from public.on_services s
       where s.business_id = p_biz.id and s.active
         and (s.category = p_req.category
              or (coalesce(p_req.pro_label,'') <> ''
                  and lower(trim(s.name)) = lower(trim(p_req.pro_label))))
         and coalesce(s.delivery_modes, p_biz.delivery_modes, '[]'::jsonb)
             @> '["urgent"]'::jsonb)
  ) then
    return false;
  end if;
  v_lat := p_biz.lat; v_lon := p_biz.lon;
  if v_lat is null then
    select lat, lon into v_lat, v_lon
      from public.on_city_coords(p_biz.city);
  end if;
  if v_lat is null then return false; end if;
  v_dist := public.on_distance_km(p_req.lat, p_req.lon, v_lat, v_lon);
  return v_dist <= p_req.radius_km and v_dist <= p_biz.urgent_radius_km;
end $$;

-- v41: may the caller read this urgent photo path? Security-definer so
-- the storage policy does not depend on the caller's RLS view of
-- on_urgent_requests (which correctly hides open requests from pros).
-- Allowed: the customer, the chosen pro, an admin, or a member of a
-- business that matches (active + category + both radii) an open,
-- unexpired request it has not declined and did not create itself.
create or replace function public.on_urgent_photo_allowed(p_path text)
returns boolean language sql stable security definer
set search_path = public as $$
  select auth.uid() is not null and exists (
    select 1 from public.on_urgent_requests r
     where p_path = any(r.photo_paths)
       and (r.customer_id = auth.uid()
            or public.on_is_admin()
            or (r.chosen_business_id is not null
                and r.status in ('confirmed','on_the_way','arrived','completed')
                and public.on_is_business_member(r.chosen_business_id))
            or (r.status = 'open' and r.expires_at > now()
                and r.customer_id <> auth.uid()
                and exists (select 1 from public.on_businesses b
                             where public.on_is_business_member(b.id)
                               and public.on_urgent_business_matches(r, b)
                               and not exists (
                                 select 1 from public.on_urgent_declines d
                                  where d.request_id = r.id
                                    and d.business_id = b.id)))))
$$;

-- ---------- create (customer) ----------
-- v40 signature: the 12 client fields + p_pro_label. The old 12-param
-- overload (if a partial ADDENDUM 9 run created it) is dropped first so
-- PostgREST can never resolve the call ambiguously. No data is touched.
drop function if exists public.on_create_urgent_request(
  text,text,text,text,double precision,double precision,text,int,text[],
  text,text,text);
create or replace function public.on_create_urgent_request(
  p_category text, p_description text, p_notes text, p_address text,
  p_lat double precision, p_lon double precision, p_city text,
  p_radius_km int, p_photo_paths text[], p_customer_name text,
  p_customer_phone text, p_idempotency_key text,
  p_pro_label text default '')
returns public.on_urgent_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_urgent_requests;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_idempotency_key is null or char_length(p_idempotency_key) < 8 then
    raise exception 'IDEMPOTENCY_KEY_REQUIRED';
  end if;
  if coalesce(trim(p_description),'') = '' then
    raise exception 'DESCRIPTION_REQUIRED';
  end if;
  if coalesce(trim(p_category),'') = '' then
    raise exception 'CATEGORY_REQUIRED';
  end if;
  if p_radius_km is null or p_radius_km not in (5,10,20,30,50) then
    raise exception 'BAD_RADIUS';
  end if;
  if coalesce(array_length(p_photo_paths,1),0) > 4 then
    raise exception 'BAD_PHOTO_PATH';
  end if;
  if p_lat is null or p_lon is null
     or p_lat not between -90 and 90 or p_lon not between -180 and 180 then
    raise exception 'LOCATION_REQUIRED';
  end if;
  -- photo paths must live in the uploader's own storage folder
  if exists (select 1 from unnest(coalesce(p_photo_paths,'{}')) as pp(path)
              where pp.path not like v_uid::text || '/urgent/%'
                 or position('..' in pp.path) > 0) then
    raise exception 'BAD_PHOTO_PATH';
  end if;
  select * into v_req from public.on_urgent_requests
   where customer_id = v_uid and idempotency_key = p_idempotency_key;
  if found then return v_req; end if;                 -- safe retry
  insert into public.on_urgent_requests
    (code, customer_id, category, pro_label, description, notes, address_text, city,
     lat, lon, radius_km, photo_paths, customer_name, customer_phone,
     status, idempotency_key)
  values
    ('URG-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8)),
     v_uid, coalesce(p_category,''), left(coalesce(p_pro_label,''),120),
     left(trim(p_description),500),
     left(coalesce(p_notes,''),500), left(coalesce(p_address,''),300),
     left(coalesce(p_city,''),80), p_lat, p_lon,
     p_radius_km,
     coalesce(p_photo_paths,'{}'), left(coalesce(p_customer_name,''),120),
     left(coalesce(p_customer_phone,''),40), 'open', p_idempotency_key)
  returning * into v_req;
  -- creation row: there is no previous status, so from_status is
  -- explicitly NULL here and only here; every later transition
  -- records the real previous status (v42)
  insert into public.on_urgent_history (request_id, actor_id, from_status, to_status)
  values (v_req.id, v_uid, null, 'open');
  insert into public.on_audit_log (actor_id, action, entity, entity_id, idempotency_key)
  values (v_uid, 'urgent.created', 'on_urgent_requests', v_req.id::text, p_idempotency_key);
  return v_req;
exception when unique_violation then
  select * into v_req from public.on_urgent_requests
   where customer_id = v_uid and idempotency_key = p_idempotency_key;
  if found then return v_req; end if;
  raise;
end $$;

-- ---------- sanitized nearby list for pros ----------
-- v41: no address/phone/coords/notes and NO photo paths in bulk —
-- only a photo count. Paths are released on demand by
-- on_urgent_photo_paths() below after re-validating the match.
drop function if exists public.on_urgent_nearby();
create or replace function public.on_urgent_nearby()
returns table (
  id uuid, code text, category text, pro_label text, description text,
  city text, distance_km double precision, radius_km int,
  photo_count int, business_id uuid, created_at timestamptz,
  my_price_agorot bigint, my_eta_minutes int, my_note text,
  my_offer_expires_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := auth.uid();
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  return query
  select r.id, r.code, r.category, r.pro_label, r.description, r.city,
         round(public.on_distance_km(r.lat, r.lon,
               coalesce(b.lat, cc.lat), coalesce(b.lon, cc.lon))::numeric, 1)::double precision,
         r.radius_km, coalesce(array_length(r.photo_paths,1),0),
         b.id, r.created_at,
         o.price_agorot, o.eta_minutes, o.note, o.expires_at
    from public.on_urgent_requests r
    join public.on_businesses b
      on (b.owner_id = v_uid or exists (
            select 1 from public.on_business_members m
             where m.business_id = b.id and m.user_id = v_uid))
    left join lateral public.on_city_coords(b.city) cc on true
    left join public.on_urgent_offers o
      on o.request_id = r.id and o.business_id = b.id
     and o.status = 'pending'
     and (o.expires_at is null or o.expires_at > now())
   where r.status = 'open'
     and r.expires_at > now()
     and r.customer_id <> v_uid
     and public.on_urgent_business_matches(r, b)
     and not exists (select 1 from public.on_urgent_declines d
                      where d.request_id = r.id and d.business_id = b.id)
   order by 7 asc, r.created_at desc;
end $$;

-- ---------- photo paths on demand (v41) ----------
-- Same gate as the storage policy, checked again here: customer /
-- chosen pro / admin, or a matching, non-declining business member
-- while the request is open and unexpired. Everyone else: FORBIDDEN,
-- and storage RLS still re-checks at sign/download time.
create or replace function public.on_urgent_photo_paths(
  p_request_id uuid, p_business_id uuid default null)
returns text[] language plpgsql stable security definer
set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_urgent_requests;
  v_biz public.on_businesses;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_req from public.on_urgent_requests where id = p_request_id;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  if v_req.customer_id = v_uid or public.on_is_admin()
     or (v_req.chosen_business_id is not null
         and v_req.status in ('confirmed','on_the_way','arrived','completed')
         and public.on_is_business_member(v_req.chosen_business_id)) then
    return v_req.photo_paths;
  end if;
  if p_business_id is null
     or not public.on_is_business_member(p_business_id) then
    raise exception 'FORBIDDEN';
  end if;
  select * into v_biz from public.on_businesses where id = p_business_id;
  if not found or v_req.status <> 'open' or v_req.expires_at <= now()
     or v_req.customer_id = v_uid
     or not public.on_urgent_business_matches(v_req, v_biz)
     or exists (select 1 from public.on_urgent_declines d
                 where d.request_id = v_req.id
                   and d.business_id = p_business_id) then
    raise exception 'FORBIDDEN';
  end if;
  return v_req.photo_paths;
end $$;

-- ---------- pro offers price + ETA (= pro approval) ----------
create or replace function public.on_urgent_offer(
  p_request_id uuid, p_business_id uuid, p_price_agorot bigint,
  p_eta_minutes int, p_note text)
returns public.on_urgent_offers
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_urgent_requests;
  v_biz public.on_businesses;
  v_offer public.on_urgent_offers;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_price_agorot is null or p_price_agorot < 0
     or p_eta_minutes is null or p_eta_minutes <= 0 or p_eta_minutes > 10080 then
    raise exception 'PRICE_AND_ETA_REQUIRED';
  end if;
  select * into v_req from public.on_urgent_requests
   where id = p_request_id for update;               -- atomic vs accept
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  -- the business must belong to the caller; nobody offers for another
  if not public.on_is_business_member(p_business_id) then
    raise exception 'FORBIDDEN';
  end if;
  select * into v_biz from public.on_businesses where id = p_business_id;
  if not found then raise exception 'BUSINESS_NOT_FOUND'; end if;
  if v_biz.lifecycle_status in ('draft','suspended')
     or v_biz.verification = 'rejected' then
    raise exception 'BUSINESS_INACTIVE';
  end if;
  if v_req.customer_id = v_uid then raise exception 'FORBIDDEN'; end if;
  if v_req.status <> 'open' then raise exception 'ALREADY_CONFIRMED'; end if;
  if v_req.expires_at <= now() then raise exception 'EXPIRED'; end if;
  if not public.on_urgent_business_matches(v_req, v_biz) then
    raise exception 'NOT_MATCHING';
  end if;
  -- identical live re-send (double tap / retry) = same offer, no
  -- duplicate row and no duplicate history
  select * into v_offer from public.on_urgent_offers
   where request_id = p_request_id and business_id = p_business_id
     and status = 'pending'
     and (expires_at is null or expires_at > now());
  if found and v_offer.price_agorot = p_price_agorot
     and v_offer.eta_minutes = p_eta_minutes
     and v_offer.note = left(coalesce(p_note,''),500) then
    return v_offer;
  end if;
  delete from public.on_urgent_declines
   where request_id = p_request_id and business_id = p_business_id;
  insert into public.on_urgent_offers
    (request_id, business_id, price_agorot, eta_minutes, note, status,
     expires_at)
  values (p_request_id, p_business_id, p_price_agorot, p_eta_minutes,
          left(coalesce(p_note,''),500), 'pending',
          least(v_req.expires_at, now() + interval '2 hours'))
  on conflict (request_id, business_id) do update
    set price_agorot = excluded.price_agorot,
        eta_minutes = excluded.eta_minutes,
        note = excluded.note, status = 'pending',
        expires_at = excluded.expires_at, updated_at = now()
  returning * into v_offer;
  insert into public.on_urgent_history (request_id, actor_id, from_status, to_status)
  values (p_request_id, v_uid, v_req.status, 'offer');
  insert into public.on_audit_log (actor_id, action, entity, entity_id)
  values (v_uid, 'urgent.offer', 'on_urgent_requests', p_request_id::text);
  return v_offer;
end $$;

-- ---------- pro declines (v41 verified) ----------
-- Before recording a decline ALL of these are verified server-side:
-- 1 business exists and is active, 2 it belongs to the caller,
-- 3 it matches the request category, 4 location/radius conditions,
-- 5 request status allows declining (open + unexpired),
-- 6 no duplicate/contradictory record (repeat = idempotent success
--   with no new history; a pending offer is withdrawn atomically).
create or replace function public.on_urgent_decline(
  p_request_id uuid, p_business_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_urgent_requests;
  v_biz public.on_businesses;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_req from public.on_urgent_requests
   where id = p_request_id for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  if not public.on_is_business_member(p_business_id) then
    raise exception 'FORBIDDEN';          -- not your business
  end if;
  select * into v_biz from public.on_businesses where id = p_business_id;
  if not found then raise exception 'BUSINESS_NOT_FOUND'; end if;
  if v_biz.lifecycle_status in ('draft','suspended')
     or v_biz.verification = 'rejected' or not v_biz.urgent_enabled then
    raise exception 'BUSINESS_INACTIVE';
  end if;
  if v_req.customer_id = v_uid then raise exception 'FORBIDDEN'; end if;
  if v_req.status <> 'open' then raise exception 'ALREADY_CONFIRMED'; end if;
  if v_req.expires_at <= now() then raise exception 'EXPIRED'; end if;
  if not public.on_urgent_business_matches(v_req, v_biz) then
    raise exception 'NOT_MATCHING';       -- category or radius mismatch
  end if;
  if exists (select 1 from public.on_urgent_declines
              where request_id = p_request_id
                and business_id = p_business_id) then
    return true;                          -- already declined: no-op
  end if;
  insert into public.on_urgent_declines (request_id, business_id)
  values (p_request_id, p_business_id) on conflict do nothing;
  update public.on_urgent_offers set status = 'withdrawn', updated_at = now()
   where request_id = p_request_id and business_id = p_business_id
     and status = 'pending';
  insert into public.on_urgent_history (request_id, actor_id, from_status, to_status)
  values (p_request_id, v_uid, v_req.status, 'declined_by_pro');
  insert into public.on_audit_log (actor_id, action, entity, entity_id)
  values (v_uid, 'urgent.declined', 'on_urgent_requests', p_request_id::text);
  return true;
end $$;

-- ---------- customer accepts / declines an offer (atomic) ----------
-- v42 FIX: an expired offer is persisted as status='expired' and the
-- (unchanged, still-open) request is RETURNED. v41 raised
-- 'OFFER_EXPIRED' after the UPDATE, which aborted the transaction and
-- rolled the expiry back, leaving the offer 'pending' forever.
-- Contract: accept succeeds only when the returned row has
-- status='confirmed'; a returned row that is not confirmed after an
-- accept attempt means the offer had expired (now saved as such).
create or replace function public.on_urgent_respond_offer(
  p_offer_id uuid, p_accept boolean)
returns public.on_urgent_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_offer public.on_urgent_offers;
  v_req public.on_urgent_requests;
  v_from text;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_offer from public.on_urgent_offers
   where id = p_offer_id for update;
  if not found then raise exception 'NO_OFFER'; end if;
  select * into v_req from public.on_urgent_requests
   where id = v_offer.request_id for update;         -- the double-approve lock
  if v_req.customer_id <> v_uid and not public.on_is_admin() then
    raise exception 'FORBIDDEN';
  end if;
  v_from := v_req.status;                            -- real previous status
  if v_offer.status <> 'pending' then raise exception 'NO_OFFER'; end if;
  if v_offer.expires_at is not null and v_offer.expires_at <= now() then
    -- persist the expiry and COMMIT it by returning normally; never
    -- raise after this update or PostgreSQL rolls it back (v42)
    update public.on_urgent_offers set status = 'expired', updated_at = now()
     where id = v_offer.id and status = 'pending';
    insert into public.on_urgent_history (request_id, actor_id, from_status, to_status)
    values (v_req.id, v_uid, v_from, 'offer_expired');
    insert into public.on_audit_log (actor_id, action, entity, entity_id)
    values (v_uid, 'urgent.offer_expired', 'on_urgent_requests', v_req.id::text);
    return v_req;                    -- not confirmed: offer had expired
  end if;
  if v_req.status <> 'open' then raise exception 'ALREADY_CONFIRMED'; end if;
  if p_accept and v_req.expires_at <= now() then
    raise exception 'EXPIRED';       -- no writes yet: safe to raise
  end if;
  if not p_accept then
    update public.on_urgent_offers set status = 'declined', updated_at = now()
     where id = v_offer.id;
    insert into public.on_urgent_history (request_id, actor_id, from_status, to_status)
    values (v_req.id, v_uid, v_from, 'offer_declined');
    insert into public.on_audit_log (actor_id, action, entity, entity_id)
    values (v_uid, 'urgent.offer_declined', 'on_urgent_requests', v_req.id::text);
    return v_req;                                    -- still open for others
  end if;
  update public.on_urgent_offers set status = 'accepted', updated_at = now()
   where id = v_offer.id;
  -- other offers: already-expired ones are saved as expired (v42),
  -- live ones are superseded by the chosen pro
  update public.on_urgent_offers set status = 'expired', updated_at = now()
   where request_id = v_req.id and id <> v_offer.id and status = 'pending'
     and expires_at is not null and expires_at <= now();
  update public.on_urgent_offers set status = 'superseded', updated_at = now()
   where request_id = v_req.id and id <> v_offer.id and status = 'pending';
  update public.on_urgent_requests
     set status = 'confirmed', chosen_business_id = v_offer.business_id,
         agreed_price_agorot = v_offer.price_agorot,
         eta_minutes = v_offer.eta_minutes, updated_at = now()
   where id = v_req.id returning * into v_req;
  insert into public.on_urgent_history (request_id, actor_id, from_status, to_status)
  values (v_req.id, v_uid, v_from, 'customer_approved'),
         (v_req.id, v_uid, v_from, 'confirmed');
  insert into public.on_audit_log (actor_id, action, entity, entity_id)
  values (v_uid, 'urgent.confirmed', 'on_urgent_requests', v_req.id::text);
  return v_req;
end $$;

-- ---------- expand radius (customer, open only, growing only) ----------
create or replace function public.on_urgent_expand_radius(
  p_request_id uuid, p_radius_km int)
returns public.on_urgent_requests
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_req public.on_urgent_requests;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_req from public.on_urgent_requests
   where id = p_request_id for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  if v_req.customer_id <> v_uid and not public.on_is_admin() then
    raise exception 'FORBIDDEN';
  end if;
  if v_req.status <> 'open' then raise exception 'ALREADY_CONFIRMED'; end if;
  if p_radius_km not in (5,10,20,30,50) or p_radius_km <= v_req.radius_km then
    raise exception 'BAD_RADIUS';
  end if;
  update public.on_urgent_requests
     set radius_km = p_radius_km, updated_at = now(),
         expires_at = greatest(expires_at, now() + interval '2 hours')
   where id = v_req.id returning * into v_req;
  insert into public.on_urgent_history (request_id, actor_id, from_status, to_status)
  values (v_req.id, v_uid, 'open', 'radius_' || p_radius_km);
  -- (status was verified 'open' above, before the radius update)
  return v_req;
end $$;

-- ---------- status transitions (tracking + cancel + reopen) ----------
create or replace function public.on_urgent_set_status(
  p_request_id uuid, p_status text)
returns public.on_urgent_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_urgent_requests;
  v_is_customer boolean; v_is_chosen boolean; v_ok boolean := false;
  v_from text;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_req from public.on_urgent_requests
   where id = p_request_id for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  v_is_customer := v_req.customer_id = v_uid;
  v_is_chosen := v_req.chosen_business_id is not null
    and public.on_is_business_member(v_req.chosen_business_id);
  if not (v_is_customer or v_is_chosen or public.on_is_admin()) then
    raise exception 'FORBIDDEN';
  end if;
  -- v42 FIX: capture the REAL previous status BEFORE any update, so
  -- the history row below never gets NULL and never the new status
  -- (the UPDATE ... returning * into v_req overwrites v_req.status).
  v_from := v_req.status;
  if p_status = v_req.status then
    -- idempotent retry of the actor's own completed transition only
    if (v_is_customer and p_status = 'cancelled')
       or (v_is_chosen and p_status in ('on_the_way','arrived','completed'))
       or public.on_is_admin() then
      return v_req;
    end if;
    raise exception 'ILLEGAL_TRANSITION % -> %', v_from, p_status;
  end if;
  if p_status = 'cancelled' and v_is_customer
     and v_req.status in ('open','confirmed','on_the_way') then v_ok := true; end if;
  if p_status = 'open' and v_is_chosen and v_req.status = 'confirmed' then v_ok := true; end if;
  if p_status = 'on_the_way' and v_is_chosen and v_req.status = 'confirmed' then v_ok := true; end if;
  if p_status = 'arrived' and v_is_chosen and v_req.status = 'on_the_way' then v_ok := true; end if;
  if p_status = 'completed' and v_is_chosen and v_req.status = 'arrived' then v_ok := true; end if;
  if not v_ok then
    raise exception 'ILLEGAL_TRANSITION % -> %', v_req.status, p_status;
  end if;
  if p_status = 'cancelled' then
    -- v42: no offer may stay live/accepted on a cancelled request
    update public.on_urgent_offers set status = 'withdrawn', updated_at = now()
     where request_id = v_req.id and status in ('pending','accepted');
    update public.on_urgent_requests
       set status = 'cancelled', updated_at = now()
     where id = v_req.id returning * into v_req;
  elsif p_status = 'open' then  -- chosen pro cancels: reopen to other pros
    update public.on_urgent_offers set status = 'withdrawn', updated_at = now()
     where request_id = v_req.id and status = 'accepted';
    update public.on_urgent_requests
       set status = 'open', chosen_business_id = null,
           agreed_price_agorot = null, eta_minutes = null,
           expires_at = greatest(expires_at, now() + interval '2 hours'),
           updated_at = now()
     where id = v_req.id returning * into v_req;
  else
    update public.on_urgent_requests
       set status = p_status, updated_at = now()
     where id = v_req.id returning * into v_req;
  end if;
  -- from_status = v_from: the status before this transition (v42)
  insert into public.on_urgent_history (request_id, actor_id, from_status, to_status)
  values (v_req.id, v_uid, v_from, p_status);
  insert into public.on_audit_log (actor_id, action, entity, entity_id)
  values (v_uid, 'urgent.' || p_status, 'on_urgent_requests', v_req.id::text);
  return v_req;
end $$;

-- ---------- RLS: private by default ----------
alter table public.on_urgent_requests enable row level security;
alter table public.on_urgent_offers   enable row level security;
alter table public.on_urgent_declines enable row level security;
alter table public.on_urgent_history  enable row level security;

-- full row (address/phone/exact coords): customer, CHOSEN pro, admin only.
-- Other pros only ever get the sanitized on_urgent_nearby() copy, and only
-- while the request is open — after confirmation it vanishes for them.
drop policy if exists on_urgent_requests_read on public.on_urgent_requests;
create policy on_urgent_requests_read on public.on_urgent_requests
  for select to authenticated using (customer_id = auth.uid()
    or (chosen_business_id is not null
        and public.on_is_business_member(chosen_business_id))
    or public.on_is_admin());

drop policy if exists on_urgent_offers_read on public.on_urgent_offers;
create policy on_urgent_offers_read on public.on_urgent_offers
  for select to authenticated using (
    public.on_is_business_member(business_id)
    or exists (select 1 from public.on_urgent_requests r
                where r.id = request_id and r.customer_id = auth.uid())
    or public.on_is_admin());

drop policy if exists on_urgent_declines_read on public.on_urgent_declines;
create policy on_urgent_declines_read on public.on_urgent_declines
  for select to authenticated using (public.on_is_business_member(business_id)
    or public.on_is_admin());

drop policy if exists on_urgent_history_read on public.on_urgent_history;
create policy on_urgent_history_read on public.on_urgent_history
  for select to authenticated using (
    exists (select 1 from public.on_urgent_requests r
             where r.id = request_id
               and (r.customer_id = auth.uid()
                    or (r.chosen_business_id is not null
                        and public.on_is_business_member(r.chosen_business_id))))
    or public.on_is_admin());

-- writes only through the RPCs above (security definer); no direct
-- insert/update/delete for API roles, and nothing is ever deleted here
revoke insert, update, delete on public.on_urgent_requests from authenticated, anon;
revoke insert, update, delete on public.on_urgent_offers   from authenticated, anon;
revoke insert, update, delete on public.on_urgent_declines from authenticated, anon;
revoke insert, update, delete on public.on_urgent_history  from authenticated, anon;
-- v41: anon gets nothing at all (incl. default-privilege leftovers)
revoke all on public.on_urgent_requests from anon;
revoke all on public.on_urgent_offers   from anon;
revoke all on public.on_urgent_declines from anon;
revoke all on public.on_urgent_history  from anon;
revoke truncate, references, trigger on public.on_urgent_requests from authenticated;
revoke truncate, references, trigger on public.on_urgent_offers   from authenticated;
revoke truncate, references, trigger on public.on_urgent_declines from authenticated;
revoke truncate, references, trigger on public.on_urgent_history  from authenticated;
grant select on public.on_urgent_requests to authenticated;
grant select on public.on_urgent_offers   to authenticated;
grant select on public.on_urgent_declines to authenticated;
grant select on public.on_urgent_history  to authenticated;

-- urgent photos (v41): customer / chosen pro / admin / MATCHING
-- non-declining business member while open+unexpired. Direct URL and
-- signed-URL creation both pass this storage RLS check.
drop policy if exists on_urgent_photo_read on storage.objects;
create policy on_urgent_photo_read on storage.objects
  for select to authenticated
  using (bucket_id = 'on-attachments'
         and public.on_urgent_photo_allowed(name));

-- ---------- Realtime publication (RLS still applies) ----------
alter table public.on_urgent_requests replica identity full;
alter table public.on_urgent_offers   replica identity full;
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    if not exists (select 1 from pg_publication_tables
                    where pubname = 'supabase_realtime'
                      and schemaname = 'public'
                      and tablename = 'on_urgent_requests') then
      alter publication supabase_realtime add table public.on_urgent_requests;
    end if;
    if not exists (select 1 from pg_publication_tables
                    where pubname = 'supabase_realtime'
                      and schemaname = 'public'
                      and tablename = 'on_urgent_offers') then
      alter publication supabase_realtime add table public.on_urgent_offers;
    end if;
  end if;
end $$;

revoke execute on function public.on_create_urgent_request(text,text,text,text,double precision,double precision,text,int,text[],text,text,text,text) from public, anon;
revoke execute on function public.on_urgent_nearby() from public, anon;
revoke execute on function public.on_urgent_offer(uuid,uuid,bigint,int,text) from public, anon;
revoke execute on function public.on_urgent_decline(uuid,uuid) from public, anon;
revoke execute on function public.on_urgent_respond_offer(uuid,boolean) from public, anon;
revoke execute on function public.on_urgent_expand_radius(uuid,int) from public, anon;
revoke execute on function public.on_urgent_set_status(uuid,text) from public, anon;
revoke execute on function public.on_urgent_photo_paths(uuid,uuid) from public, anon;
revoke execute on function public.on_urgent_photo_allowed(text) from public, anon;
revoke execute on function public.on_urgent_business_matches(public.on_urgent_requests,public.on_businesses) from public, anon;
revoke execute on function public.on_distance_km(double precision,double precision,double precision,double precision) from public, anon;
revoke execute on function public.on_city_coords(text) from public, anon;
grant execute on function public.on_create_urgent_request(text,text,text,text,double precision,double precision,text,int,text[],text,text,text,text) to authenticated;
grant execute on function public.on_urgent_nearby() to authenticated;
grant execute on function public.on_urgent_offer(uuid,uuid,bigint,int,text) to authenticated;
grant execute on function public.on_urgent_decline(uuid,uuid) to authenticated;
grant execute on function public.on_urgent_respond_offer(uuid,boolean) to authenticated;
grant execute on function public.on_urgent_expand_radius(uuid,int) to authenticated;
grant execute on function public.on_urgent_set_status(uuid,text) to authenticated;
grant execute on function public.on_urgent_photo_paths(uuid,uuid) to authenticated;
-- policy/RPC evaluation runs as the caller for these two helpers
grant execute on function public.on_urgent_photo_allowed(text) to authenticated;
grant execute on function public.on_urgent_business_matches(public.on_urgent_requests,public.on_businesses) to authenticated;

-- ---------- guest gate server enforcement (ADDENDUM 14, guarded) ----------
-- Same definitions as ADDENDUM 14 in schema.sql, included here so the
-- one owner run also closes the anon hole the security review flagged:
-- a guest with the publishable key could otherwise select=* and read
-- business name/phone/address. Guarded so missing optional tables
-- (on_ads) can never abort the urgent deployment above. Authenticated
-- read behavior is unchanged.
revoke select on public.on_businesses from anon;
do $$
declare
  v_cols text;
begin
  select string_agg(quote_ident(column_name), ', ')
    into v_cols
    from information_schema.columns
   where table_schema = 'public' and table_name = 'on_businesses'
     and column_name in ('id','client_id','category','city',
       'opening_hours','service_areas','lifecycle_status','verification',
       'is_demo','urgent_enabled','urgent_radius_km',
       'delivery_modes','created_at','updated_at');
  if v_cols is not null then
    execute 'grant select (' || v_cols
      || ') on public.on_businesses to anon';
  end if;
end $$;
grant select on public.on_businesses to authenticated;

revoke select on public.on_reviews from anon;
grant select (business_id, stars, body, created_at)
  on public.on_reviews to anon;
grant select on public.on_reviews to authenticated;

drop policy if exists on_businesses_read on public.on_businesses;
drop policy if exists on_businesses_read_anon on public.on_businesses;
create policy on_businesses_read_anon on public.on_businesses
  for select to anon using (
    lifecycle_status not in ('draft','suspended')
    and verification <> 'rejected');
drop policy if exists on_businesses_read_auth on public.on_businesses;
create policy on_businesses_read_auth on public.on_businesses
  for select to authenticated using (true);

drop policy if exists on_services_read on public.on_services;
drop policy if exists on_services_read_anon on public.on_services;
create policy on_services_read_anon on public.on_services
  for select to anon using (exists (
    select 1 from public.on_businesses b
     where b.id = business_id
       and b.lifecycle_status not in ('draft','suspended')
       and b.verification <> 'rejected'));
drop policy if exists on_services_read_auth on public.on_services;
create policy on_services_read_auth on public.on_services
  for select to authenticated using (true);

drop policy if exists on_slots_read on public.on_availability_slots;
drop policy if exists on_slots_read_anon on public.on_availability_slots;
create policy on_slots_read_anon on public.on_availability_slots
  for select to anon using (exists (
    select 1 from public.on_businesses b
     where b.id = business_id
       and b.lifecycle_status not in ('draft','suspended')
       and b.verification <> 'rejected'));
drop policy if exists on_slots_read_auth on public.on_availability_slots;
create policy on_slots_read_auth on public.on_availability_slots
  for select to authenticated using (true);

drop policy if exists on_reviews_read on public.on_reviews;
drop policy if exists on_reviews_read_anon on public.on_reviews;
create policy on_reviews_read_anon on public.on_reviews
  for select to anon using (exists (
    select 1 from public.on_businesses b
     where b.id = business_id
       and b.lifecycle_status not in ('draft','suspended')
       and b.verification <> 'rejected'));
drop policy if exists on_reviews_read_auth on public.on_reviews;
create policy on_reviews_read_auth on public.on_reviews
  for select to authenticated using (true);

do $$ begin
  if to_regclass('public.on_ads') is not null then
    revoke insert, update, delete on public.on_ads from anon;
  end if;
end $$;

-- action RPCs stay authenticated-only (re-assert where deployed)
do $$
declare
  v_fn text;
begin
  foreach v_fn in array array[
    'public.on_create_request(uuid,uuid,text,text,text,text)',
    'public.on_create_request_v2(uuid,uuid,text,text,text,text,text,text,int,text)',
    'public.on_create_request_v3(uuid,uuid,text,text,text,text,text,text,int,text,text,text[])',
    'public.on_create_urgent_request(text,text,text,text,double precision,double precision,text,int,text[],text,text,text,text)',
    'public.on_ad_lead(uuid,text,text,text)',
    'public.on_ad_event(uuid,text)']
  loop
    if to_regprocedure(v_fn) is not null then
      execute 'revoke execute on function ' || v_fn || ' from public, anon';
      execute 'grant execute on function ' || v_fn || ' to authenticated';
    end if;
  end loop;
end $$;

-- ---------- proof + schema-cache reload ----------
-- (these SELECTs print in the SQL Editor result grid after Run)
select 'tables' as check_name, string_agg(tablename, ', ' order by tablename) as result
  from pg_tables
 where schemaname = 'public' and tablename like 'on_urgent%';
-- expect: on_urgent_declines, on_urgent_history, on_urgent_offers, on_urgent_requests

select 'function' as check_name,
       p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' as result
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public'
   and p.proname in ('on_create_urgent_request','on_urgent_nearby',
                     'on_urgent_offer','on_urgent_decline',
                     'on_urgent_respond_offer','on_urgent_expand_radius',
                     'on_urgent_set_status','on_urgent_photo_paths',
                     'on_urgent_photo_allowed')
 order by p.proname;
-- expect all 9, on_create_urgent_request with 13 params ending p_pro_label text

select 'rls_policies' as check_name,
       string_agg(policyname, ', ' order by policyname) as result
  from pg_policies
 where schemaname = 'public' and tablename like 'on_urgent%';
-- expect: on_urgent_declines_read, on_urgent_history_read,
--         on_urgent_offers_read, on_urgent_requests_read

select 'business_columns' as check_name,
       string_agg(column_name, ', ' order by column_name) as result
  from information_schema.columns
 where table_schema = 'public' and table_name = 'on_businesses'
   and column_name in ('lat','lon','urgent_enabled','urgent_radius_km',
                       'delivery_modes');
-- expect all 5

select 'photo_bucket' as check_name,
       id || ' public=' || public::text
         || ' limit=' || coalesce(file_size_limit::text,'none') as result
  from storage.buckets where id = 'on-attachments';
-- expect: on-attachments public=false limit=26214400

select 'storage_policies' as check_name,
       string_agg(policyname, ', ' order by policyname) as result
  from pg_policies
 where schemaname = 'storage' and tablename = 'objects'
   and (policyname like 'on_attachments%' or policyname like 'on_urgent%');
-- expect: on_attachments_own_delete/insert/select/update,
--         on_urgent_photo_read

select 'anon_urgent_grants' as check_name,
       coalesce(string_agg(table_name || ':' || privilege_type, ', '),
                'none') as result
  from information_schema.role_table_grants
 where grantee = 'anon' and table_schema = 'public'
   and table_name like 'on_urgent%';
-- expect: none

select 'v42_expired_offer_persists' as check_name,
       case when pg_get_functiondef(p.oid) like '%status = ''expired''%'
             and pg_get_functiondef(p.oid) not like '%raise exception ''OFFER_EXPIRED''%'
            then 'PASS - expiry is saved and returned, never raised'
            else 'FAIL - old v41 raise still present' end as result
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and p.proname = 'on_urgent_respond_offer';
-- expect: PASS

select 'v42_history_from_status' as check_name,
       case when pg_get_functiondef(p.oid) like '%v_from := v_req.status%'
             and pg_get_functiondef(p.oid) like '%v_uid, v_from, p_status%'
            then 'PASS - from_status is the real previous status'
            else 'FAIL - from_status may be NULL' end as result
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and p.proname = 'on_urgent_set_status';
-- expect: PASS

notify pgrst, 'reload schema';

commit;
