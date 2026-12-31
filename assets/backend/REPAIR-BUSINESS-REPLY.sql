-- OPEN NOW on_business_reply MINIMAL REPAIR — DO NOT RUN WITHOUT OWNER APPROVAL
-- Root cause: ADDENDUM 11 was uploaded to GitHub but never executed in Supabase (stopped before run); live probe 404 PGRST202.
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
