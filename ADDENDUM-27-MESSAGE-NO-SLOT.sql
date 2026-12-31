-- OPEN NOW ADDENDUM 27 PREPARED ONLY — DO NOT RUN WITHOUT OWNER APPROVAL
-- ADDENDUM 27 — 2026-12-31 — message the business owner with NO free
-- slot (client v117, owner request: "כפתור הודעה לבעל עסק צריך להיות
-- בכרטיס התוצאה איפה שמסומן, גם בלי משבצות פנויות").
-- Run this section ONCE in the Supabase SQL Editor. Safe to re-run.
-- Additive only: no table/column/row is dropped, on_create_request
-- v1/v2/v3 keep working unchanged, existing requests are untouched.
--
-- What it adds:
--  1. on_create_request_v4 — identical to on_create_request_v3
--     (ADDENDUM 11) except p_slot_id may be NULL: the request is then
--     a plain message to the business owner (slot_id stays NULL,
--     status Pending, lands in the business request inbox, customer
--     keeps the tracking copy). With a slot id it behaves exactly
--     like v3 (capacity lock, SLOT_FULL / SLOT_PAST / duplicate
--     guards). on_requests.slot_id is already nullable in the base
--     schema, so no table change is needed.
--  2. The ADDENDUM 11 columns are added if missing (no-ops when
--     ADDENDUM 8/10/11 already ran) so this file also works on a
--     server where ADDENDUM 11 was never run.
--  3. Execute is granted to authenticated only (revoked from
--     public/anon), same as v3. RLS on on_requests is unchanged:
--     only the customer, business members and admin can read it.
--
-- Until this runs, the v117 client is honest: tapping "הודעה" with
-- no free slot opens the message form, and on send it reports that
-- the message was NOT sent and names this addendum. Nothing is
-- marked as sent without a server row.
-- ============================================================================

-- columns this section relies on (no-ops when ADDENDUM 8/10/11 ran)
alter table public.on_requests
  add column if not exists kind text not null default '',
  add column if not exists location_text text not null default '',
  add column if not exists quantity int not null default 1,
  add column if not exists customer_photo_url text not null default '',
  add column if not exists seen_price_agorot bigint,
  add column if not exists business_note text not null default '',
  add column if not exists read_by_business_at timestamptz,
  add column if not exists read_by_customer_at timestamptz,
  add column if not exists delivery_mode text not null default '',
  add column if not exists description text not null default '',
  add column if not exists attachment_paths text[] not null default '{}',
  add column if not exists business_reply text not null default '',
  add column if not exists business_reply_at timestamptz;

-- ---------- request creation v4 (slot optional) ----------
create or replace function public.on_create_request_v4(
  p_service_id uuid, p_slot_id uuid, p_customer_name text,
  p_customer_phone text, p_description text, p_idempotency_key text,
  p_kind text default '', p_location text default '',
  p_quantity int default 1, p_customer_photo_url text default '',
  p_delivery_mode text default '', p_attachment_paths text[] default '{}')
returns public.on_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_svc public.on_services;
  v_slot public.on_availability_slots;
  v_req public.on_requests;
  v_kind text := coalesce(p_kind, '');
  v_mode text := coalesce(p_delivery_mode, '');
  v_desc text := btrim(coalesce(p_description, ''));
  v_paths text[] := coalesce(p_attachment_paths, '{}');
  v_path text;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_idempotency_key is null or char_length(p_idempotency_key) < 8 then
    raise exception 'IDEMPOTENCY_KEY_REQUIRED';
  end if;
  if v_kind not in ('', 'appointment', 'visit', 'home', 'remote', 'product',
                    'pickup', 'delivery', 'urgent', 'quote') then
    v_kind := '';
  end if;
  if v_mode not in ('', 'at_business', 'at_customer', 'remote',
                    'delivery_pickup', 'appointment', 'urgent') then
    v_mode := '';
  end if;
  if char_length(v_desc) > 500 then
    raise exception 'DESCRIPTION_TOO_LONG';
  end if;
  if v_desc = '' and (v_kind in ('home', 'remote', 'urgent', 'quote')
                      or v_mode in ('at_customer', 'remote', 'urgent')) then
    raise exception 'DESCRIPTION_REQUIRED';
  end if;
  -- a message with no time must still say something
  if p_slot_id is null and v_desc = '' then
    raise exception 'DESCRIPTION_REQUIRED';
  end if;
  if coalesce(array_length(v_paths, 1), 0) > 3 then
    raise exception 'TOO_MANY_ATTACHMENTS';
  end if;
  foreach v_path in array v_paths loop
    if v_path is null or split_part(v_path, '/', 1) <> v_uid::text
       or v_path like '%..%' then
      raise exception 'ATTACHMENT_FORBIDDEN';
    end if;
  end loop;

  select * into v_req from public.on_requests
   where customer_id = v_uid and idempotency_key = p_idempotency_key;
  if found then return v_req; end if;                 -- safe retry

  select * into v_svc from public.on_services where id = p_service_id and active;
  if not found then raise exception 'SERVICE_NOT_FOUND'; end if;

  if p_slot_id is not null then
    select * into v_slot from public.on_availability_slots
     where id = p_slot_id and service_id = p_service_id
       and business_id = v_svc.business_id
     for update;                                        -- capacity lock
    if not found then raise exception 'SLOT_NOT_FOUND'; end if;
    if (v_slot.slot_date + v_slot.slot_time)
         <= (now() at time zone 'Asia/Jerusalem') then
      raise exception 'SLOT_PAST';
    end if;
    if exists (select 1 from public.on_requests r
                where r.customer_id = v_uid and r.service_id = p_service_id
                  and r.slot_id = p_slot_id
                  and r.status in ('Pending', 'Confirmed', 'InProgress')) then
      raise exception 'DUPLICATE_REQUEST';
    end if;
    if v_slot.booked >= v_slot.capacity then raise exception 'SLOT_FULL'; end if;

    perform set_config('on.slot_booking', '1', true);
    update public.on_availability_slots
       set booked = booked + 1, updated_at = now() where id = v_slot.id;
  end if;

  insert into public.on_requests
    (code, customer_id, business_id, service_id, slot_id, customer_name,
     customer_phone, note, description, attachment_paths, price_agorot,
     seen_price_agorot, kind, delivery_mode, location_text, quantity,
     customer_photo_url, status, idempotency_key, read_by_customer_at)
  values
    ('ON-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8)),
     v_uid, v_svc.business_id, v_svc.id, p_slot_id,
     coalesce(p_customer_name, ''), coalesce(p_customer_phone, ''),
     v_desc, v_desc, v_paths, v_svc.price_agorot, v_svc.price_agorot,
     v_kind, v_mode, left(coalesce(p_location, ''), 200),
     least(999, greatest(1, coalesce(p_quantity, 1))),
     left(coalesce(p_customer_photo_url, ''), 500),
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

revoke execute on function public.on_create_request_v4(uuid,uuid,text,text,text,text,text,text,int,text,text,text[]) from public, anon;
grant execute on function public.on_create_request_v4(uuid,uuid,text,text,text,text,text,text,int,text,text,text[]) to authenticated;

notify pgrst, 'reload schema';

-- Verify (read-only, after running):
-- select proname from pg_proc where proname = 'on_create_request_v4';
