-- ROLLBACK ADDENDUM 19 — OPEN NOW MATCH only (v7 guard fix,
-- 2026-12-31). Removes ONLY the 7 tables + 15 functions created by
-- ADDENDUM-19-MATCH.sql (v6; provenance marker stamped by the
-- migration is still 'OPEN-NOW-ADDENDUM-19-MATCH-v4', unchanged).
-- Touches no existing OPEN NOW table, function
-- or data (incl. on_business_reply PASS). WARNING: deletes all MATCH
-- data (profiles/posts/matches/messages/notifications). Run only on
-- explicit owner decision; never as a routine step.
--
-- PROVENANCE GUARD (NO-GO fix 1): before dropping anything, every
-- existing on_match object must carry the marker comment
-- 'OPEN-NOW-ADDENDUM-19-MATCH-v4' stamped by the migration. If any
-- table/function with a MATCH name exists WITHOUT that marker (for
-- example it pre-dates ADDENDUM 19, or was created by the old v1-v3
-- files), the whole transaction aborts and NOTHING is deleted — the
-- owner must inspect and decide manually. Objects that are simply
-- absent are skipped, so a partial state can still be cleaned.
-- v7: the table check covers relkind 'r' (regular table) AND 'p'
-- (partitioned table) — the two kinds DROP TABLE can remove. Before
-- v7 a foreign partitioned table carrying a MATCH name was invisible
-- to the guard and could have been dropped unchecked; now it must
-- carry the marker like any regular table, or the guard raises
-- before the first DROP and the whole transaction aborts with
-- nothing deleted.
-- No CASCADE: if some other object depends on a MATCH table, the
-- drop fails and the transaction rolls back untouched.
begin;

do $$
declare v_unmarked text;
begin
  select string_agg(obj, ', ' order by obj) into v_unmarked from (
    select 'table public.' || c.relname
           || ' (relkind ' || c.relkind || ')' as obj
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'public' and c.relkind in ('r', 'p')
       and c.relname in ('on_match_profiles','on_match_posts',
         'on_match_matches','on_match_messages','on_match_blocks',
         'on_match_reports','on_match_notifications')
       and coalesce(obj_description(c.oid, 'pg_class'), '')
           not like 'OPEN-NOW-ADDENDUM-19-MATCH-v4%'
    union all
    select 'function public.' || p.proname || '('
           || pg_get_function_identity_arguments(p.oid) || ')'
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('on_match_score','on_match_notify',
         'on_match_run_for_post','on_match_upsert_profile',
         'on_match_upsert_post','on_match_candidates',
         'on_match_opportunities','on_match_my','on_match_decide',
         'on_match_send_message','on_match_messages_list',
         'on_match_end','on_match_block','on_match_report',
         'on_match_mark_notifications_read')
       and coalesce(obj_description(p.oid, 'pg_proc'), '')
           not like 'OPEN-NOW-ADDENDUM-19-MATCH-v4%'
  ) s;
  if v_unmarked is not null then
    raise exception
      'ROLLBACK ABORTED: these objects do not carry the ADDENDUM 19 '
      'v4 provenance marker and were NOT deleted (%). They may '
      'pre-date ADDENDUM 19; owner inspection required.', v_unmarked;
  end if;
end $$;

-- Guard passed: every existing object below carries the v4 marker
-- stamped by the migration. Policies, indexes, grants and
-- comments go with their tables/functions; nothing else is
-- touched. The migration creates
-- no domain/enum/range types (its preflight only refuses to start
-- if such an on_match* type already exists), so there is nothing of
-- that kind to drop here; a foreign type depending on a MATCH table
-- would make the drop fail without CASCADE and roll back untouched.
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
drop function if exists public.on_match_run_for_post(uuid, int);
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
