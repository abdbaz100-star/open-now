-- =====================================================================
-- ADDENDUM 22 — MATCH: opening a chat marks its messages read
-- (2026-12-31, client v93)
-- Owner request: on the home screen, a button/rows when there are
-- unread messages; tapping goes straight to that message.
-- Client v93 shows unread conversations on home (newest first,
-- tap opens that exact chat) and marks them read locally on open.
-- This addendum makes the server agree: on_match_messages_list
-- (the call that opens a chat) also marks THIS match's unread
-- new_message notifications read for the caller, so the home rows
-- stay gone after a reload. Other conversations and other
-- notification kinds are untouched. Identical to ADDENDUM 19's
-- on_match_messages_list otherwise (participant + chat-open rules
-- unchanged). Run ONCE in the Supabase SQL Editor (owner approval).
-- Safe to re-run. NOT deployed by the client build; the client
-- works before and after it runs (before: read state is local to
-- the session only).
-- =====================================================================
begin;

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
  -- Same read rule as the direct RLS policy (NO-GO fix 4).
  if m.status not in ('accepted','ended')
     or m.post_owner_decision <> 'accepted'
     or m.profile_owner_decision <> 'accepted' then
    raise exception 'CHAT_NOT_OPEN';
  end if;
  -- v93: opening this chat = its messages are read (this match only).
  update public.on_match_notifications
     set is_read = true
   where user_id = auth.uid()
     and match_id = p_match_id
     and kind = 'new_message'
     and not is_read;
  return query select * from public.on_match_messages
    where match_id = p_match_id order by created_at;
end $$;

commit;

-- Verify (as a signed-in participant via the app):
-- 1. Other side sends a message -> home shows the unread row.
-- 2. Tap the row on home -> that exact chat opens.
-- 3. Back to home + reload -> the row is gone; other unread
--    conversations (if any) still show.
