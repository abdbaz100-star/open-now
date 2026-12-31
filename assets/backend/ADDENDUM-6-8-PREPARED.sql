-- OPEN NOW ADDENDUM 6+8 PREPARED ONLY — DO NOT RUN WITHOUT OWNER APPROVAL
-- ADDENDUM 6 — 2026-12-30 — booking-flow completion. Run this section ONCE
-- in the SQL Editor (after ADDENDUM 2). Safe to re-run. Additive only:
-- no table, column or existing row is dropped or rewritten.
--
-- What it closes, server-side (the client already guards all three, but
-- the server is the authority against another device / a direct API call):
--  1. Duplicate booking: one ACTIVE request per customer + service + slot.
--     A second submit with a fresh idempotency key raises
--     DUPLICATE_REQUEST instead of taking a second place. A partial unique
--     index enforces it even under parallel submits. Cancelled/Rejected/
--     Completed requests do not block a new booking of the same slot.
--     NOTE: if duplicate active rows already exist, index creation fails
--     loudly and nothing is deleted — cancel the duplicates first.
--  2. Past slots: on_create_request / on_offer_alt / on_accept_alt raise
--     SLOT_PAST for a slot whose date+time already passed (Asia/Jerusalem,
--     the business timezone; slot_date/slot_time carry no zone).
--  3. History truth: on_set_request_status recorded from_status=null; it
--     now records the real previous status, so on_request_history is a
--     complete action history the client reloads after refresh/re-login.
-- Capacity safety is unchanged: FOR UPDATE slot lock + booked<=capacity.
-- ============================================================================

create unique index if not exists on_requests_one_active_per_slot
  on public.on_requests (customer_id, service_id, slot_id)
  where status in ('Pending','Confirmed','InProgress') and slot_id is not null;

create or replace function public.on_create_request(
  p_service_id uuid, p_slot_id uuid, p_customer_name text,
  p_customer_phone text, p_note text, p_idempotency_key text)
returns public.on_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_svc public.on_services;
  v_slot public.on_availability_slots;
  v_req public.on_requests;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_idempotency_key is null or char_length(p_idempotency_key) < 8 then
    raise exception 'IDEMPOTENCY_KEY_REQUIRED';
  end if;

  select * into v_req from public.on_requests
   where customer_id = v_uid and idempotency_key = p_idempotency_key;
  if found then return v_req; end if;                 -- safe retry

  select * into v_svc from public.on_services where id = p_service_id and active;
  if not found then raise exception 'SERVICE_NOT_FOUND'; end if;

  select * into v_slot from public.on_availability_slots
   where id = p_slot_id and service_id = p_service_id
     and business_id = v_svc.business_id
   for update;                                          -- capacity lock
  if not found then raise exception 'SLOT_NOT_FOUND'; end if;
  if (v_slot.slot_date + v_slot.slot_time)
       <= (now() at time zone 'Asia/Jerusalem') then
    raise exception 'SLOT_PAST';
  end if;
  if exists (select 1 from public.on_requests r
              where r.customer_id = v_uid and r.service_id = p_service_id
                and r.slot_id = p_slot_id
                and r.status in ('Pending','Confirmed','InProgress')) then
    raise exception 'DUPLICATE_REQUEST';
  end if;
  if v_slot.booked >= v_slot.capacity then raise exception 'SLOT_FULL'; end if;

  perform set_config('on.slot_booking', '1', true);     -- guard: RPC may move booked
  update public.on_availability_slots
     set booked = booked + 1, updated_at = now() where id = v_slot.id;

  insert into public.on_requests
    (code, customer_id, business_id, service_id, slot_id, customer_name,
     customer_phone, note, price_agorot, status, idempotency_key)
  values
    ('ON-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8)),
     v_uid, v_svc.business_id, v_svc.id, v_slot.id,
     coalesce(p_customer_name,''), coalesce(p_customer_phone,''),
     coalesce(p_note,''), v_svc.price_agorot, 'Pending', p_idempotency_key)
  returning * into v_req;

  insert into public.on_request_history (request_id, actor_id, to_status)
  values (v_req.id, v_uid, 'Pending');
  insert into public.on_audit_log (actor_id, action, entity, entity_id, idempotency_key)
  values (v_uid, 'request.created', 'on_requests', v_req.id::text, p_idempotency_key);
  return v_req;
exception when unique_violation then
  select * into v_req from public.on_requests
   where customer_id = v_uid and idempotency_key = p_idempotency_key;
  if found then return v_req; end if;                   -- concurrent retry
  raise exception 'DUPLICATE_REQUEST';                  -- parallel duplicate
end $$;

create or replace function public.on_set_request_status(
  p_request_id uuid, p_status public.on_request_status)
returns public.on_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_requests;
  v_from public.on_request_status;
  v_is_customer boolean;
  v_is_member boolean;
  v_ok boolean := false;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_req from public.on_requests where id = p_request_id for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  v_from := v_req.status;
  v_is_customer := v_req.customer_id = v_uid;
  v_is_member := public.on_is_business_member(v_req.business_id);
  if not (v_is_customer or v_is_member or public.on_is_admin()) then
    raise exception 'FORBIDDEN';
  end if;

  if v_req.status = 'Pending' and p_status in ('Confirmed','Rejected') and v_is_member then v_ok := true; end if;
  if v_req.status in ('Pending','Confirmed') and p_status = 'Cancelled' and v_is_customer then v_ok := true; end if;
  if v_req.status = 'Confirmed' and p_status = 'InProgress' and v_is_member then v_ok := true; end if;
  if v_req.status = 'InProgress' and p_status = 'Completed' and v_is_member then v_ok := true; end if;
  if not v_ok then raise exception 'ILLEGAL_TRANSITION % -> %', v_req.status, p_status; end if;

  if p_status in ('Cancelled','Rejected') and v_req.slot_id is not null then
    perform set_config('on.slot_booking', '1', true);   -- guard: RPC may move booked
    update public.on_availability_slots
       set booked = greatest(0, booked - 1), updated_at = now()
     where id = v_req.slot_id;
  end if;

  update public.on_requests set status = p_status, alt_slot_id = null, updated_at = now()
   where id = v_req.id returning * into v_req;
  insert into public.on_request_history (request_id, actor_id, from_status, to_status)
  values (v_req.id, v_uid, v_from::text, p_status::text);
  insert into public.on_audit_log (actor_id, action, entity, entity_id)
  values (v_uid, 'request.' || lower(p_status::text), 'on_requests', v_req.id::text);
  return v_req;
end $$;

create or replace function public.on_offer_alt(
  p_request_id uuid, p_alt_slot_id uuid)
returns public.on_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_requests;
  v_slot public.on_availability_slots;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_req from public.on_requests where id = p_request_id for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  if not (public.on_is_business_member(v_req.business_id) or public.on_is_admin()) then
    raise exception 'FORBIDDEN';
  end if;
  if v_req.status <> 'Pending' then
    raise exception 'ILLEGAL_TRANSITION % -> AltProposed', v_req.status;
  end if;
  select * into v_slot from public.on_availability_slots
   where id = p_alt_slot_id and service_id = v_req.service_id
     and business_id = v_req.business_id;
  if not found then raise exception 'SLOT_NOT_FOUND'; end if;
  if v_slot.id = v_req.slot_id then raise exception 'ALT_SAME_SLOT'; end if;
  if (v_slot.slot_date + v_slot.slot_time)
       <= (now() at time zone 'Asia/Jerusalem') then
    raise exception 'SLOT_PAST';
  end if;
  if v_slot.booked >= v_slot.capacity then raise exception 'SLOT_FULL'; end if;
  -- proposal only: the original slot stays held until the customer accepts
  update public.on_requests set alt_slot_id = v_slot.id, updated_at = now()
   where id = v_req.id returning * into v_req;
  insert into public.on_request_history (request_id, actor_id, from_status, to_status)
  values (v_req.id, v_uid, v_req.status::text, 'AltProposed');
  insert into public.on_audit_log (actor_id, action, entity, entity_id)
  values (v_uid, 'request.alt_proposed', 'on_requests', v_req.id::text);
  return v_req;
end $$;

create or replace function public.on_accept_alt(p_request_id uuid)
returns public.on_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_requests;
  v_alt public.on_availability_slots;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_req from public.on_requests where id = p_request_id for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  if v_req.customer_id <> v_uid and not public.on_is_admin() then
    raise exception 'FORBIDDEN';
  end if;
  if v_req.alt_slot_id is null then raise exception 'NO_ALT_PROPOSED'; end if;
  -- lock both slots in id order: two customers swapping slots cannot deadlock
  perform 1 from public.on_availability_slots
   where id in (v_req.alt_slot_id, v_req.slot_id) order by id for update;
  select * into v_alt from public.on_availability_slots
   where id = v_req.alt_slot_id and business_id = v_req.business_id;
  if not found then raise exception 'SLOT_NOT_FOUND'; end if;
  if (v_alt.slot_date + v_alt.slot_time)
       <= (now() at time zone 'Asia/Jerusalem') then
    raise exception 'SLOT_PAST';
  end if;
  if v_alt.booked >= v_alt.capacity then raise exception 'SLOT_FULL'; end if;
  perform set_config('on.slot_booking', '1', true);     -- guard: RPC may move booked
  if v_req.slot_id is not null then
    update public.on_availability_slots
       set booked = greatest(0, booked - 1), updated_at = now()
     where id = v_req.slot_id;
  end if;
  update public.on_availability_slots
     set booked = booked + 1, updated_at = now() where id = v_alt.id;
  update public.on_requests
     set slot_id = v_alt.id, alt_slot_id = null, updated_at = now()
   where id = v_req.id returning * into v_req;
  insert into public.on_request_history (request_id, actor_id, from_status, to_status)
  values (v_req.id, v_uid, v_req.status::text, 'AltAccepted');
  insert into public.on_audit_log (actor_id, action, entity, entity_id)
  values (v_uid, 'request.alt_accepted', 'on_requests', v_req.id::text);
  return v_req;
end $$;

revoke execute on function public.on_create_request(uuid,uuid,text,text,text,text) from public, anon;
revoke execute on function public.on_set_request_status(uuid,public.on_request_status) from public, anon;
revoke execute on function public.on_offer_alt(uuid,uuid) from public, anon;
revoke execute on function public.on_accept_alt(uuid) from public, anon;
grant execute on function public.on_create_request(uuid,uuid,text,text,text,text) to authenticated;
grant execute on function public.on_set_request_status(uuid,public.on_request_status) to authenticated;
grant execute on function public.on_offer_alt(uuid,uuid) to authenticated;
grant execute on function public.on_accept_alt(uuid) to authenticated;

-- verification after running this section:
--   select indexname from pg_indexes
--    where indexname = 'on_requests_one_active_per_slot';
--   -- as a signed-in customer, a second active request for the same
--   -- service+slot must fail with DUPLICATE_REQUEST, and a past slot
--   -- with SLOT_PAST; on_request_history.from_status is never null on
--   -- status transitions after this addendum.

-- ============================================================================
-- ADDENDUM 8 — 2026-12-30 — smart orders center for business owners (v24).
-- Run this section ONCE in the SQL Editor (after ADDENDUM 6). Safe to
-- re-run. Additive only: no table/column/row is dropped, existing orders
-- and businesses keep working, and the old RPC signatures stay valid.
--
-- Status at write time (probed read-only 2026-12-30 evening, publishable
-- key): on_business_offer does NOT exist yet (PGRST202). The client is
-- honest about that: a priced offer on a server request reports "not
-- sent — run ADDENDUM 8" until this section is deployed and a real
-- offer/accept round-trip is tested with two accounts. Local/demo
-- requests run the same two-sided flow inside the session, labeled.
--
-- What it adds:
--  1. Request detail columns: kind (appointment/visit/home/remote/
--     product/pickup/delivery/quote), location_text, quantity,
--     customer_photo_url, seen_price_agorot (the price the customer saw,
--     snapshotted from the published service price at creation).
--  2. Priced-offer columns + RPCs: on_business_offer (business member
--     only, Pending only; final price + approved slot + note; the order
--     stays Pending) and on_customer_respond_offer (customer only;
--     accept -> Confirmed at the agreed price/slot atomically, decline
--     -> back to the business, still Pending). No order is ever final
--     before BOTH sides approved. Row locks prevent double approval.
--  3. Read markers: read_by_business_at / read_by_customer_at +
--     on_mark_request_read, so unread badges survive refresh/devices.
--  4. on_create_request_v2: same atomic creation as on_create_request
--     plus the detail columns. The client tries v2 first and falls back
--     to v1 (details encoded in the note) until this addendum runs.
--  5. on_offer_alt / on_set_request_status now clear a pending priced
--     offer, so a request can never carry two live proposals.
--  6. Supabase Realtime: on_requests + on_request_history join the
--     supabase_realtime publication (RLS still decides which rows each
--     account receives — a business only gets its own). Until then the
--     client shows its 20-second auto-refresh as exactly that.
-- ============================================================================

alter table public.on_requests
  add column if not exists kind text not null default '',
  add column if not exists location_text text not null default '',
  add column if not exists quantity int not null default 1,
  add column if not exists customer_photo_url text not null default '',
  add column if not exists seen_price_agorot bigint,
  add column if not exists offer_price_agorot bigint,
  add column if not exists offer_slot_id uuid
    references public.on_availability_slots(id) on delete set null,
  add column if not exists offer_note text not null default '',
  add column if not exists offer_status text not null default '',
  add column if not exists offer_at timestamptz,
  add column if not exists business_note text not null default '',
  add column if not exists read_by_business_at timestamptz,
  add column if not exists read_by_customer_at timestamptz;

do $$ begin
  alter table public.on_requests
    add constraint on_requests_kind_check
    check (kind in ('','appointment','visit','home','remote','product',
                    'pickup','delivery','quote'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.on_requests
    add constraint on_requests_quantity_check
    check (quantity between 1 and 999);
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.on_requests
    add constraint on_requests_offer_status_check
    check (offer_status in ('','awaiting_customer','accepted','declined'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.on_requests
    add constraint on_requests_offer_price_check
    check (offer_price_agorot is null or offer_price_agorot >= 0);
exception when duplicate_object then null; end $$;

-- existing rows: the price they carry is the price the customer saw
update public.on_requests
   set seen_price_agorot = price_agorot
 where seen_price_agorot is null;

create index if not exists on_requests_offer_pending
  on public.on_requests (business_id, offer_status)
  where offer_status = 'awaiting_customer';

-- ---------- request creation v2 (details + seen-price snapshot) ----------
create or replace function public.on_create_request_v2(
  p_service_id uuid, p_slot_id uuid, p_customer_name text,
  p_customer_phone text, p_note text, p_idempotency_key text,
  p_kind text default '', p_location text default '',
  p_quantity int default 1, p_customer_photo_url text default '')
returns public.on_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_svc public.on_services;
  v_slot public.on_availability_slots;
  v_req public.on_requests;
  v_kind text := coalesce(p_kind,'');
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_idempotency_key is null or char_length(p_idempotency_key) < 8 then
    raise exception 'IDEMPOTENCY_KEY_REQUIRED';
  end if;
  if v_kind not in ('','appointment','visit','home','remote','product',
                    'pickup','delivery','quote') then
    v_kind := '';
  end if;

  select * into v_req from public.on_requests
   where customer_id = v_uid and idempotency_key = p_idempotency_key;
  if found then return v_req; end if;                 -- safe retry

  select * into v_svc from public.on_services where id = p_service_id and active;
  if not found then raise exception 'SERVICE_NOT_FOUND'; end if;

  select * into v_slot from public.on_availability_slots
   where id = p_slot_id and service_id = p_service_id
     and business_id = v_svc.business_id
   for update;                                          -- capacity lock
  if not found then raise exception 'SLOT_NOT_FOUND'; end if;
  if (v_slot.slot_date + v_slot.slot_time)
       <= (now() at time zone 'Asia/Jerusalem') then
    raise exception 'SLOT_PAST';
  end if;
  if exists (select 1 from public.on_requests r
              where r.customer_id = v_uid and r.service_id = p_service_id
                and r.slot_id = p_slot_id
                and r.status in ('Pending','Confirmed','InProgress')) then
    raise exception 'DUPLICATE_REQUEST';
  end if;
  if v_slot.booked >= v_slot.capacity then raise exception 'SLOT_FULL'; end if;

  perform set_config('on.slot_booking', '1', true);
  update public.on_availability_slots
     set booked = booked + 1, updated_at = now() where id = v_slot.id;

  insert into public.on_requests
    (code, customer_id, business_id, service_id, slot_id, customer_name,
     customer_phone, note, price_agorot, seen_price_agorot, kind,
     location_text, quantity, customer_photo_url, status, idempotency_key,
     read_by_customer_at)
  values
    ('ON-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8)),
     v_uid, v_svc.business_id, v_svc.id, v_slot.id,
     coalesce(p_customer_name,''), coalesce(p_customer_phone,''),
     coalesce(p_note,''), v_svc.price_agorot, v_svc.price_agorot, v_kind,
     left(coalesce(p_location,''),200),
     least(999, greatest(1, coalesce(p_quantity,1))),
     left(coalesce(p_customer_photo_url,''),500),
     'Pending', p_idempotency_key, now())
  returning * into v_req;

  insert into public.on_request_history (request_id, actor_id, to_status)
  values (v_req.id, v_uid, 'Pending');
  insert into public.on_audit_log (actor_id, action, entity, entity_id, idempotency_key)
  values (v_uid, 'request.created', 'on_requests', v_req.id::text, p_idempotency_key);
  return v_req;
exception when unique_violation then
  select * into v_req from public.on_requests
   where customer_id = v_uid and idempotency_key = p_idempotency_key;
  if found then return v_req; end if;
  raise exception 'DUPLICATE_REQUEST';
end $$;

-- ---------- business sends a priced offer (אישור עם מחיר) ----------
create or replace function public.on_business_offer(
  p_request_id uuid, p_price_agorot bigint, p_slot_id uuid, p_note text)
returns public.on_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_requests;
  v_slot public.on_availability_slots;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_price_agorot is null or p_price_agorot < 0 then
    raise exception 'PRICE_REQUIRED';
  end if;
  select * into v_req from public.on_requests where id = p_request_id for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  if not (public.on_is_business_member(v_req.business_id) or public.on_is_admin()) then
    raise exception 'FORBIDDEN';
  end if;
  if v_req.status <> 'Pending' then
    raise exception 'ILLEGAL_TRANSITION % -> OfferProposed', v_req.status;
  end if;
  select * into v_slot from public.on_availability_slots
   where id = p_slot_id and service_id = v_req.service_id
     and business_id = v_req.business_id;
  if not found then raise exception 'SLOT_NOT_FOUND'; end if;
  if (v_slot.slot_date + v_slot.slot_time)
       <= (now() at time zone 'Asia/Jerusalem') then
    raise exception 'SLOT_PAST';
  end if;
  -- a different slot must still have a free place; the requested slot is
  -- already held by this request, so it needs no extra place
  if v_slot.id is distinct from v_req.slot_id
     and v_slot.booked >= v_slot.capacity then
    raise exception 'SLOT_FULL';
  end if;
  -- proposal only: status stays Pending until the customer accepts;
  -- any alternative-time proposal is replaced by this offer
  update public.on_requests
     set offer_price_agorot = p_price_agorot,
         offer_slot_id = v_slot.id,
         offer_note = left(coalesce(p_note,''),500),
         offer_status = 'awaiting_customer',
         offer_at = now(),
         alt_slot_id = null,
         read_by_business_at = now(),
         read_by_customer_at = null,
         updated_at = now()
   where id = v_req.id returning * into v_req;
  insert into public.on_request_history (request_id, actor_id, from_status, to_status)
  values (v_req.id, v_uid, v_req.status::text, 'OfferProposed');
  insert into public.on_audit_log (actor_id, action, entity, entity_id)
  values (v_uid, 'request.offer_proposed', 'on_requests', v_req.id::text);
  return v_req;
end $$;

-- ---------- customer accepts / declines the priced offer ----------
create or replace function public.on_customer_respond_offer(
  p_request_id uuid, p_accept boolean)
returns public.on_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_requests;
  v_offer_slot public.on_availability_slots;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_req from public.on_requests where id = p_request_id for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  if v_req.customer_id <> v_uid and not public.on_is_admin() then
    raise exception 'FORBIDDEN';
  end if;
  if v_req.status <> 'Pending' or v_req.offer_status <> 'awaiting_customer' then
    raise exception 'NO_OFFER';
  end if;

  if not p_accept then
    update public.on_requests
       set offer_status = 'declined', offer_slot_id = null,
           read_by_customer_at = now(), read_by_business_at = null,
           updated_at = now()
     where id = v_req.id returning * into v_req;
    insert into public.on_request_history (request_id, actor_id, from_status, to_status)
    values (v_req.id, v_uid, 'Pending', 'OfferDeclined');
    insert into public.on_audit_log (actor_id, action, entity, entity_id)
    values (v_uid, 'request.offer_declined', 'on_requests', v_req.id::text);
    return v_req;
  end if;

  -- accept: lock both slots in id order (no deadlock on swaps), verify
  -- the offered slot, move the booking, confirm at the agreed price
  perform 1 from public.on_availability_slots
   where id in (v_req.offer_slot_id, v_req.slot_id) order by id for update;
  select * into v_offer_slot from public.on_availability_slots
   where id = v_req.offer_slot_id and business_id = v_req.business_id;
  if not found then raise exception 'SLOT_NOT_FOUND'; end if;
  if (v_offer_slot.slot_date + v_offer_slot.slot_time)
       <= (now() at time zone 'Asia/Jerusalem') then
    raise exception 'SLOT_PAST';
  end if;
  if v_offer_slot.id is distinct from v_req.slot_id then
    if v_offer_slot.booked >= v_offer_slot.capacity then
      raise exception 'SLOT_FULL';
    end if;
    perform set_config('on.slot_booking', '1', true);
    if v_req.slot_id is not null then
      update public.on_availability_slots
         set booked = greatest(0, booked - 1), updated_at = now()
       where id = v_req.slot_id;
    end if;
    update public.on_availability_slots
       set booked = booked + 1, updated_at = now() where id = v_offer_slot.id;
  end if;

  update public.on_requests
     set slot_id = v_offer_slot.id,
         price_agorot = coalesce(offer_price_agorot, price_agorot),
         business_note = offer_note,
         offer_status = 'accepted', offer_slot_id = null,
         alt_slot_id = null, status = 'Confirmed',
         read_by_customer_at = now(), read_by_business_at = null,
         updated_at = now()
   where id = v_req.id returning * into v_req;
  insert into public.on_request_history (request_id, actor_id, from_status, to_status)
  values (v_req.id, v_uid, 'Pending', 'OfferAccepted'),
         (v_req.id, v_uid, 'Pending', 'Confirmed');
  insert into public.on_audit_log (actor_id, action, entity, entity_id)
  values (v_uid, 'request.offer_accepted', 'on_requests', v_req.id::text);
  return v_req;
end $$;

-- ---------- read markers (unread badges) ----------
create or replace function public.on_mark_request_read(p_request_id uuid)
returns public.on_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_requests;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_req from public.on_requests where id = p_request_id for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  if v_req.customer_id = v_uid then
    update public.on_requests set read_by_customer_at = now(), updated_at = now()
     where id = v_req.id returning * into v_req;
  elsif public.on_is_business_member(v_req.business_id) or public.on_is_admin() then
    update public.on_requests set read_by_business_at = now(), updated_at = now()
     where id = v_req.id returning * into v_req;
  else
    raise exception 'FORBIDDEN';
  end if;
  return v_req;
end $$;

-- ---------- alternative-time / status changes clear a pending offer ----
create or replace function public.on_offer_alt(
  p_request_id uuid, p_alt_slot_id uuid)
returns public.on_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_requests;
  v_slot public.on_availability_slots;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_req from public.on_requests where id = p_request_id for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  if not (public.on_is_business_member(v_req.business_id) or public.on_is_admin()) then
    raise exception 'FORBIDDEN';
  end if;
  if v_req.status <> 'Pending' then
    raise exception 'ILLEGAL_TRANSITION % -> AltProposed', v_req.status;
  end if;
  select * into v_slot from public.on_availability_slots
   where id = p_alt_slot_id and service_id = v_req.service_id
     and business_id = v_req.business_id;
  if not found then raise exception 'SLOT_NOT_FOUND'; end if;
  if v_slot.id = v_req.slot_id then raise exception 'ALT_SAME_SLOT'; end if;
  if (v_slot.slot_date + v_slot.slot_time)
       <= (now() at time zone 'Asia/Jerusalem') then
    raise exception 'SLOT_PAST';
  end if;
  if v_slot.booked >= v_slot.capacity then raise exception 'SLOT_FULL'; end if;
  update public.on_requests
     set alt_slot_id = v_slot.id,
         offer_status = '', offer_slot_id = null,
         read_by_business_at = now(), read_by_customer_at = null,
         updated_at = now()
   where id = v_req.id returning * into v_req;
  insert into public.on_request_history (request_id, actor_id, from_status, to_status)
  values (v_req.id, v_uid, v_req.status::text, 'AltProposed');
  insert into public.on_audit_log (actor_id, action, entity, entity_id)
  values (v_uid, 'request.alt_proposed', 'on_requests', v_req.id::text);
  return v_req;
end $$;

create or replace function public.on_set_request_status(
  p_request_id uuid, p_status public.on_request_status)
returns public.on_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_requests;
  v_from public.on_request_status;
  v_is_customer boolean;
  v_is_member boolean;
  v_ok boolean := false;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_req from public.on_requests where id = p_request_id for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  v_from := v_req.status;
  v_is_customer := v_req.customer_id = v_uid;
  v_is_member := public.on_is_business_member(v_req.business_id);
  if not (v_is_customer or v_is_member or public.on_is_admin()) then
    raise exception 'FORBIDDEN';
  end if;

  if v_req.status = 'Pending' and p_status in ('Confirmed','Rejected') and v_is_member then v_ok := true; end if;
  if v_req.status in ('Pending','Confirmed') and p_status = 'Cancelled' and v_is_customer then v_ok := true; end if;
  if v_req.status = 'Confirmed' and p_status = 'InProgress' and v_is_member then v_ok := true; end if;
  if v_req.status = 'InProgress' and p_status = 'Completed' and v_is_member then v_ok := true; end if;
  if not v_ok then raise exception 'ILLEGAL_TRANSITION % -> %', v_req.status, p_status; end if;

  if p_status in ('Cancelled','Rejected') and v_req.slot_id is not null then
    perform set_config('on.slot_booking', '1', true);
    update public.on_availability_slots
       set booked = greatest(0, booked - 1), updated_at = now()
     where id = v_req.slot_id;
  end if;

  update public.on_requests
     set status = p_status, alt_slot_id = null,
         offer_status = '', offer_slot_id = null,
         read_by_business_at = case when v_is_member then now()
                                    else read_by_business_at end,
         read_by_customer_at = case when v_is_customer then now()
                                    else read_by_customer_at end,
         updated_at = now()
   where id = v_req.id returning * into v_req;
  insert into public.on_request_history (request_id, actor_id, from_status, to_status)
  values (v_req.id, v_uid, v_from::text, p_status::text);
  insert into public.on_audit_log (actor_id, action, entity, entity_id)
  values (v_uid, 'request.' || lower(p_status::text), 'on_requests', v_req.id::text);
  return v_req;
end $$;

-- ---------- Supabase Realtime publication (RLS still applies) ----------
alter table public.on_requests replica identity full;
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables
                      where pubname = 'supabase_realtime'
                        and schemaname = 'public' and tablename = 'on_requests') then
    alter publication supabase_realtime add table public.on_requests;
  end if;
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables
                      where pubname = 'supabase_realtime'
                        and schemaname = 'public' and tablename = 'on_request_history') then
    alter publication supabase_realtime add table public.on_request_history;
  end if;
end $$;

revoke execute on function public.on_create_request_v2(uuid,uuid,text,text,text,text,text,text,int,text) from public, anon;
revoke execute on function public.on_business_offer(uuid,bigint,uuid,text) from public, anon;
revoke execute on function public.on_customer_respond_offer(uuid,boolean) from public, anon;
revoke execute on function public.on_mark_request_read(uuid) from public, anon;
grant execute on function public.on_create_request_v2(uuid,uuid,text,text,text,text,text,text,int,text) to authenticated;
grant execute on function public.on_business_offer(uuid,bigint,uuid,text) to authenticated;
grant execute on function public.on_customer_respond_offer(uuid,boolean) to authenticated;
grant execute on function public.on_mark_request_read(uuid) to authenticated;

-- verification after running this section:
--   select column_name from information_schema.columns
--    where table_name = 'on_requests' and column_name like 'offer%';
--   -- expect offer_price_agorot, offer_slot_id, offer_note,
--   -- offer_status, offer_at
--   select tablename from pg_publication_tables
--    where pubname = 'supabase_realtime' and tablename like 'on_%';
--   -- expect on_requests and on_request_history
--   -- two-account live test (customer + business, different emails):
--   -- customer sends a request -> it appears unread in the business
--   -- inbox (Realtime or within 20s); business sends a priced offer ->
--   -- status stays Pending, customer sees the offer; customer accepts
--   -- -> Confirmed at the agreed price on BOTH sides; repeat and
--   -- decline -> back to Pending with no confirmation. A second
--   -- business account must never see the request (RLS), and anon
--   -- calls to the new RPCs must fail 401/42501.


-- ============================================================================
