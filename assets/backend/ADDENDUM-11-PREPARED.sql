-- OPEN NOW ADDENDUM 11 PREPARED ONLY — DO NOT RUN WITHOUT OWNER APPROVAL
-- ADDENDUM 11 — 2026-12-30 — free-text description on every request (v27).
-- Run this section ONCE in the SQL Editor (after ADDENDUM 8 and 10).
-- Safe to re-run. Additive only: no table/column/row is dropped, existing
-- orders, businesses and accounts keep working, and the v1/v2 RPC
-- signatures stay valid.
--
-- Status at write time (probed read-only 2026-12-30 evening, publishable
-- key): on_requests.description does NOT exist yet (42703) and
-- on_create_request_v3 / on_business_reply do NOT exist yet (PGRST202).
-- The client is honest about that: the description text is saved on the
-- request through the existing v2/v1 note path until this section runs,
-- and a photo/video attachment is NOT sent (the request is held with an
-- explicit message) rather than silently dropped.
--
-- What it adds:
--  1. on_requests.description — the customer's own words ("מה אתה
--     צריך?"), max 500 chars, stored on the request record. Backfilled
--     from the existing note (meta suffix stripped). note keeps mirroring
--     the same text so older clients still display it.
--  2. on_requests.attachment_paths — private on-attachments bucket paths
--     (photo/video, max 3). Every path must live under the customer's
--     own folder (auth.uid()/...), enforced in the RPC.
--  3. on_requests.business_reply (+ at) — the business answer to the
--     customer: a question, arrival note or any message. Price + final
--     time still go through on_business_offer (ADDENDUM 8).
--  4. on_create_request_v3 — same atomic creation as v2 plus description,
--     delivery_mode and attachments. Description is REQUIRED server-side
--     for kind home/remote/urgent/quote (DESCRIPTION_REQUIRED) and capped
--     at 500 chars (DESCRIPTION_TOO_LONG); simple orders
--     (product/pickup/delivery/visit/appointment) may omit it.
--  5. on_business_reply — business member only; stores the reply, marks
--     the request unread for the customer, writes history + audit.
--  6. Privacy: description/reply inherit the on_requests RLS (customer,
--     business members, admin — nobody else). Attachment files get a
--     storage SELECT policy for exactly the two parties of the request
--     that references the path. The bucket stays private; the client
--     views files through short-lived signed URLs only.
-- ============================================================================

-- columns this section relies on (no-ops when ADDENDUM 8/10 already ran)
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

do $$ begin
  alter table public.on_requests
    add constraint on_requests_description_len_check
    check (char_length(description) <= 500);
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.on_requests
    add constraint on_requests_business_reply_len_check
    check (char_length(business_reply) <= 500);
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.on_requests
    add constraint on_requests_attachment_paths_check
    check (coalesce(array_length(attachment_paths, 1), 0) <= 3);
exception when duplicate_object then null; end $$;

-- backfill: existing requests keep their words as the description
-- (the ⟦ON:...⟧ meta suffix used by the v1 fallback is stripped)
update public.on_requests
   set description = left(regexp_replace(note, E'\\n?⟦ON:[^⟧]*⟧\\s*$', ''), 500)
 where description = '' and coalesce(note, '') <> '';

-- private bucket (no-op when it already exists)
insert into storage.buckets (id, name, public)
values ('on-attachments', 'on-attachments', false)
on conflict (id) do nothing;

-- ---------- request creation v3 (description + attachments) ----------
create or replace function public.on_create_request_v3(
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
  -- the business must understand the fault/need for these request types;
  -- simple orders (product/pickup/delivery/visit/appointment) may omit it
  if v_desc = '' and (v_kind in ('home', 'remote', 'urgent', 'quote')
                      or v_mode in ('at_customer', 'remote', 'urgent')) then
    raise exception 'DESCRIPTION_REQUIRED';
  end if;
  if coalesce(array_length(v_paths, 1), 0) > 3 then
    raise exception 'TOO_MANY_ATTACHMENTS';
  end if;
  foreach v_path in array v_paths loop
    -- a customer may only attach files from their own private folder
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
                and r.status in ('Pending', 'Confirmed', 'InProgress')) then
    raise exception 'DUPLICATE_REQUEST';
  end if;
  if v_slot.booked >= v_slot.capacity then raise exception 'SLOT_FULL'; end if;

  perform set_config('on.slot_booking', '1', true);
  update public.on_availability_slots
     set booked = booked + 1, updated_at = now() where id = v_slot.id;

  insert into public.on_requests
    (code, customer_id, business_id, service_id, slot_id, customer_name,
     customer_phone, note, description, attachment_paths, price_agorot,
     seen_price_agorot, kind, delivery_mode, location_text, quantity,
     customer_photo_url, status, idempotency_key, read_by_customer_at)
  values
    ('ON-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8)),
     v_uid, v_svc.business_id, v_svc.id, v_slot.id,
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

-- ---------- business reply (question / arrival note / message) ----------
create or replace function public.on_business_reply(
  p_request_id uuid, p_message text)
returns public.on_requests
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_req public.on_requests;
  v_msg text := btrim(coalesce(p_message, ''));
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  if v_msg = '' then raise exception 'REPLY_REQUIRED'; end if;
  if char_length(v_msg) > 500 then raise exception 'REPLY_TOO_LONG'; end if;

  select * into v_req from public.on_requests
   where id = p_request_id for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
  if not (public.on_is_business_member(v_req.business_id)
          or public.on_is_admin()) then
    raise exception 'FORBIDDEN';
  end if;
  if v_req.status in ('Cancelled', 'Rejected', 'Refunded', 'Completed') then
    raise exception 'ILLEGAL_TRANSITION';
  end if;

  update public.on_requests
     set business_reply = v_msg,
         business_reply_at = now(),
         read_by_business_at = now(),
         read_by_customer_at = null,      -- customer sees it as new
         updated_at = now()
   where id = v_req.id
  returning * into v_req;

  insert into public.on_request_history
    (request_id, actor_id, from_status, to_status)
  values (v_req.id, v_uid, v_req.status::text, 'BusinessReply');
  insert into public.on_audit_log (actor_id, action, entity, entity_id)
  values (v_uid, 'request.business_reply', 'on_requests', v_req.id::text);
  return v_req;
end $$;

-- ---------- attachment privacy: only the two parties may read ----------
drop policy if exists on_request_attachment_read on storage.objects;
create policy on_request_attachment_read on storage.objects
  for select to authenticated
  using (bucket_id = 'on-attachments'
    and exists (select 1 from public.on_requests r
                 where name = any(r.attachment_paths)
                   and (r.customer_id = auth.uid()
                        or public.on_is_business_member(r.business_id)
                        or public.on_is_admin())));

revoke execute on function public.on_create_request_v3(uuid,uuid,text,text,text,text,text,text,int,text,text,text[]) from public, anon;
revoke execute on function public.on_business_reply(uuid,text) from public, anon;
grant execute on function public.on_create_request_v3(uuid,uuid,text,text,text,text,text,text,int,text,text,text[]) to authenticated;
grant execute on function public.on_business_reply(uuid,text) to authenticated;

-- verification after running this section:
--   select column_name from information_schema.columns
--    where table_name = 'on_requests'
--      and column_name in ('description','attachment_paths',
--                          'business_reply','business_reply_at');
--   -- expect all 4
--   select proname from pg_proc
--    where proname in ('on_create_request_v3','on_business_reply');
--   -- expect both
--   -- two-account live test (customer + business owner, different emails):
--   -- customer sends a request with a description + photo -> the business
--   -- sees the exact text and can open the photo (signed URL); the
--   -- customer sees the same text in request history after refresh and
--   -- on another device; a third account selecting the request or the
--   -- storage object gets no row (RLS); a home/urgent/quote request with
--   -- an empty description fails DESCRIPTION_REQUIRED; 501 chars fails
--   -- DESCRIPTION_TOO_LONG; an attachment path outside the customer's
--   -- folder fails ATTACHMENT_FORBIDDEN; the business replies with a
--   -- question -> the customer sees it in history and it is unread;
--   -- anon RPC calls must fail 401/42501.

-- ============================================================================
