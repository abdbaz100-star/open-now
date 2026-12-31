-- =====================================================================
-- ADDENDUM 25 — bell counter: opening a chat reads ALL its notices
-- (2026-12-31, client v101)
-- Owner: "אבל הן נקראו. אם לא נקרא יהיה סימן של מספר ההודעות
-- שלא נקראו." The bell showed 8 although everything was read:
-- match-accepted / approval / new-match notifications were never
-- marked read by opening the chat (ADDENDUM 22 marked new_message
-- only), so they counted forever.
-- Client v101: the badge counts only truly unread notifications;
-- opening the bell sheet marks everything shown read at once
-- (existing on_match_mark_notifications_read, unchanged), and
-- opening a chat marks that match's notices read immediately.
-- This addendum makes the server agree for the chat path:
-- on_match_messages_list now marks THIS match's unread
-- notifications of EVERY kind read for the caller (was:
-- new_message only). Other matches are untouched. Identical to
-- ADDENDUM 22 otherwise (participant + chat-open rules unchanged).
-- Run ONCE in the Supabase SQL Editor (owner approval). Safe to
-- re-run. NOT deployed by the client build; the client works
-- before and after it runs (before: chat-read state for
-- non-message kinds is session-local when other chats still have
-- unread notices, so after a reload those notices can count again
-- until the bell is opened; when the opened chat held the only
-- unread notices the client already persists via the deployed
-- on_match_mark_notifications_read, and bell-open always does).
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
  -- v101: opening this chat = everything about this match is read
  -- (messages and match-accepted/approval notices alike).
  update public.on_match_notifications
     set is_read = true
   where user_id = auth.uid()
     and match_id = p_match_id
     and not is_read;
  return query select * from public.on_match_messages
    where match_id = p_match_id order by created_at;
end $$;

commit;

-- Verify (as a signed-in participant via the app):
-- 1. Bell badge shows only notifications never opened/read.
-- 2. Open a chat -> its messages AND its approval notices stop
--    counting at once; other chats' unread still count.
-- 3. Open the bell -> everything listed is read, badge disappears.
-- 4. Reload -> the badge stays gone; a new message brings back 1.
