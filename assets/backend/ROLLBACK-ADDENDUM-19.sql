-- ROLLBACK ADDENDUM 19 — OPEN NOW MATCH only.
-- Removes ONLY the MATCH objects. Touches no existing OPEN NOW table,
-- function or data (incl. on_business_reply PASS). WARNING: deletes all
-- MATCH data (profiles/posts/matches/messages). Run only on owner decision.
begin;
drop function if exists public.on_match_mark_notifications_read();
drop function if exists public.on_match_report(uuid, text);
drop function if exists public.on_match_block(uuid, text);
drop function if exists public.on_match_end(uuid);
drop function if exists public.on_match_messages_list(uuid);
drop function if exists public.on_match_send_message(uuid, text);
drop function if exists public.on_match_decide(uuid, text);
drop function if exists public.on_match_my();
drop function if exists public.on_match_opportunities();
drop function if exists public.on_match_candidates(uuid);
drop function if exists public.on_match_upsert_post(uuid, text, text, text, text[], int, text, text, text, text, text, text);
drop function if exists public.on_match_upsert_profile(text, text, text, text[], int, text, text, text, text, text, text, text);
drop function if exists public.on_match_run_for_post(uuid);
drop function if exists public.on_match_notify(uuid, text, text, text, uuid);
drop function if exists public.on_match_score(public.on_match_posts, public.on_match_profiles);
drop table if exists public.on_match_notifications;
drop table if exists public.on_match_reports;
drop table if exists public.on_match_blocks;
drop table if exists public.on_match_messages;
drop table if exists public.on_match_matches;
drop table if exists public.on_match_posts;
drop table if exists public.on_match_profiles;
notify pgrst, 'reload schema';
commit;
