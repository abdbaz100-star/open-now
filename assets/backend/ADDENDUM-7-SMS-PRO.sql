-- ADDENDUM 7 standalone — SMS professional registration (extracted from schema.sql, idempotent)
begin;

-- signup trigger: account_type from metadata (validated), role always
-- 'customer', phone from metadata or the verified auth phone
create or replace function public.on_handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.on_profiles (id, role, account_type, display_name, phone)
  values (new.id, 'customer',
          case when new.raw_user_meta_data->>'account_type' = 'business'
               then 'business' else 'customer' end,
          coalesce(new.raw_user_meta_data->>'display_name',''),
          coalesce(nullif(new.raw_user_meta_data->>'phone',''),
                   case when coalesce(new.phone,'') <> ''
                        then '+' || ltrim(new.phone, '+') else '' end))
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists on_now_auth_user_created on auth.users;
create trigger on_now_auth_user_created
  after insert on auth.users
  for each row execute function public.on_handle_new_user();

-- secure business_owner assignment: confirmed email OR confirmed phone
create or replace function public.on_claim_business_owner()
returns table (role public.on_role, account_type text)
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_prof public.on_profiles;
  v_meta jsonb;
  v_phone text;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;
  -- business_owner only for a confirmed account: email confirmation for
  -- email signups, SMS verification (phone_confirmed_at) for phone
  -- signups — either proves ownership of the account identifier
  if not exists (select 1 from auth.users u
                  where u.id = v_uid
                    and (u.email_confirmed_at is not null
                         or u.phone_confirmed_at is not null)) then
    raise exception 'ACCOUNT_NOT_CONFIRMED';
  end if;
  -- legacy account without a profile row: create it as customer first
  select u.raw_user_meta_data,
         case when coalesce(u.phone,'') <> ''
              then '+' || ltrim(u.phone, '+') else '' end
    into v_meta, v_phone
    from auth.users u where u.id = v_uid;
  insert into public.on_profiles (id, role, account_type, display_name, phone)
  values (v_uid, 'customer',
          case when v_meta->>'account_type' = 'business'
               then 'business' else 'customer' end,
          coalesce(v_meta->>'display_name',''),
          coalesce(nullif(v_meta->>'phone',''), v_phone))
  on conflict (id) do nothing;
  select * into v_prof from public.on_profiles
   where id = v_uid for update;
  if not found then raise exception 'PROFILE_NOT_FOUND'; end if;
  if v_prof.role in ('business_owner','admin') then
    return query select v_prof.role, v_prof.account_type;  -- idempotent
    return;
  end if;
  -- customer / business_staff -> business_owner, own row only, audited.
  -- The guard trigger admits exactly this move under the flag below.
  perform set_config('on.role_assignment', 'business_owner_claim', true);
  update public.on_profiles
     set role = 'business_owner', account_type = 'business', updated_at = now()
   where id = v_uid
   returning * into v_prof;
  insert into public.on_audit_log
    (actor_id, actor_role, action, entity, entity_id)
  values (v_uid, 'business_owner', 'role.business_owner_claimed',
          'on_profiles', v_uid::text);
  return query select v_prof.role, v_prof.account_type;
end $$;
revoke execute on function public.on_claim_business_owner() from public, anon;
grant execute on function public.on_claim_business_owner() to authenticated;
commit;
select proname, pg_get_functiondef(oid) like '%phone_confirmed_at%' as accepts_phone from pg_proc where proname='on_claim_business_owner';
