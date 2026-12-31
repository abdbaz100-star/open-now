-- ============================================================================
-- OPEN NOW v42 — automated SERVER tests for the two urgent fixes.
-- Run AFTER MIGRATION-URGENT-REQUEST-FIX-v42.sql, in Supabase SQL Editor.
--
-- Safe: everything runs in ONE transaction that ends with ROLLBACK —
-- no request/offer/history row is kept, no charge, no message sent.
-- It only needs two EXISTING ids (fill them in below):
--   customer_id = on_profiles.id of any registered customer
--   business_id = on_businesses.id of any existing business
-- (Table Editor -> on_profiles / on_businesses -> copy an id.)
--
-- Expected output: 8 rows, all result = PASS. Any failure raises
-- 'V42 TEST FAIL: ...' and the whole transaction rolls back.
-- ============================================================================

begin;

create temp table v42_cfg (customer_id uuid, business_id uuid) on commit drop;
insert into v42_cfg values (
  '00000000-0000-0000-0000-000000000000',  -- <<< customer on_profiles.id
  '00000000-0000-0000-0000-000000000000'   -- <<< business on_businesses.id
);

create temp table v42_results (test text, result text) on commit drop;

do $$
declare
  v_customer uuid; v_business uuid; v_owner uuid;
  v_req public.on_urgent_requests;
  v_offer_id uuid; v_status text; v_from text; v_to text;
begin
  select customer_id, business_id into v_customer, v_business from v42_cfg;
  if v_customer = '00000000-0000-0000-0000-000000000000'
     or v_business = '00000000-0000-0000-0000-000000000000' then
    raise exception 'V42 TEST SETUP: fill in customer_id and business_id at the top of this file';
  end if;
  if not exists (select 1 from public.on_profiles where id = v_customer) then
    raise exception 'V42 TEST SETUP: customer_id not found in on_profiles';
  end if;
  select owner_id into v_owner from public.on_businesses where id = v_business;
  if v_owner is null then
    raise exception 'V42 TEST SETUP: business_id not found in on_businesses';
  end if;

  -- act as the customer (auth.uid() reads these GUCs, as PostgREST sets them)
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_customer, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', v_customer::text, true);

  -- ---------- fix 1: approving an expired offer persists 'expired' ----------
  v_req := public.on_create_urgent_request(
    'electrician', 'v42 server test', '', 'test address',
    31.252, 34.791, 'beersheba', 50, '{}', 'v42 test', '',
    'v42-test-' || gen_random_uuid()::text, 'electrician');
  insert into public.on_urgent_offers
    (request_id, business_id, price_agorot, eta_minutes, note, status, expires_at)
  values (v_req.id, v_business, 10000, 30, 'v42', 'pending',
          now() - interval '1 minute')
  returning id into v_offer_id;

  v_req := public.on_urgent_respond_offer(v_offer_id, true);  -- approve attempt
  if v_req.status <> 'open' then
    raise exception 'V42 TEST FAIL: expired offer confirmed the request (%)', v_req.status;
  end if;
  insert into v42_results values
    ('1a approve expired offer does not confirm', 'PASS');

  select status into v_status from public.on_urgent_offers where id = v_offer_id;
  if v_status <> 'expired' then
    raise exception 'V42 TEST FAIL: offer status is % instead of expired (rollback bug)', v_status;
  end if;
  insert into v42_results values
    ('1b expired offer is SAVED as expired after approve attempt', 'PASS');

  select from_status, to_status into v_from, v_to
    from public.on_urgent_history
   where request_id = v_req.id order by id desc limit 1;
  if v_to <> 'offer_expired' or v_from <> 'open' then
    raise exception 'V42 TEST FAIL: history % -> % instead of open -> offer_expired', v_from, v_to;
  end if;
  insert into v42_results values
    ('1c offer_expired history keeps real from_status', 'PASS');

  -- ---------- fix 2: set_status history from_status is real, never NULL ----------
  v_req := public.on_urgent_set_status(v_req.id, 'cancelled');
  select from_status, to_status into v_from, v_to
    from public.on_urgent_history
   where request_id = v_req.id order by id desc limit 1;
  if v_to <> 'cancelled' or v_from is null or v_from <> 'open' then
    raise exception 'V42 TEST FAIL: cancel history % -> % instead of open -> cancelled', v_from, v_to;
  end if;
  insert into v42_results values
    ('2a cancel history from_status = open (not NULL)', 'PASS');

  -- full tracking chain: confirmed -> on_the_way -> arrived -> completed
  v_req := public.on_create_urgent_request(
    'electrician', 'v42 server test 2', '', 'test address',
    31.252, 34.791, 'beersheba', 50, '{}', 'v42 test', '',
    'v42-test-' || gen_random_uuid()::text, 'electrician');
  insert into public.on_urgent_offers
    (request_id, business_id, price_agorot, eta_minutes, note, status, expires_at)
  values (v_req.id, v_business, 12000, 20, 'v42', 'pending',
          now() + interval '1 hour')
  returning id into v_offer_id;
  v_req := public.on_urgent_respond_offer(v_offer_id, true);
  if v_req.status <> 'confirmed' then
    raise exception 'V42 TEST FAIL: live offer did not confirm (%)', v_req.status;
  end if;
  insert into v42_results values ('2b live offer still confirms', 'PASS');

  -- act as the chosen business owner for arrival tracking
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);

  v_req := public.on_urgent_set_status(v_req.id, 'on_the_way');
  select from_status into v_from from public.on_urgent_history
   where request_id = v_req.id and to_status = 'on_the_way'
   order by id desc limit 1;
  if v_from <> 'confirmed' then
    raise exception 'V42 TEST FAIL: on_the_way from_status = % instead of confirmed', v_from;
  end if;
  insert into v42_results values
    ('2c on_the_way history from_status = confirmed', 'PASS');

  v_req := public.on_urgent_set_status(v_req.id, 'arrived');
  v_req := public.on_urgent_set_status(v_req.id, 'completed');
  select from_status into v_from from public.on_urgent_history
   where request_id = v_req.id and to_status = 'completed'
   order by id desc limit 1;
  if v_from <> 'arrived' then
    raise exception 'V42 TEST FAIL: completed from_status = % instead of arrived', v_from;
  end if;
  insert into v42_results values
    ('2d completed history from_status = arrived', 'PASS');

  if exists (select 1 from public.on_urgent_history
              where request_id = v_req.id
                and to_status <> 'open' and from_status is null) then
    raise exception 'V42 TEST FAIL: a transition history row has NULL from_status';
  end if;
  insert into v42_results values
    ('2e no transition history row has NULL from_status', 'PASS');
end $$;

select test, result from v42_results order by test;
-- expect 8 rows, all PASS

rollback;  -- nothing from this test is kept
