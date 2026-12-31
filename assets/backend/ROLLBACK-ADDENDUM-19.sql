-- ROLLBACK ADDENDUM 19 — OPEN NOW MATCH only (v8 guard fix,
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
-- v8: checking the partitioned parent alone is not enough —
-- dropping a partitioned table also removes its partitions, and a
-- partition attached to a MATCH parent need not itself carry a
-- MATCH name. The guard therefore also walks pg_inherits
-- recursively from every MATCH partitioned table ('p') and
-- requires the same v4 marker on EVERY descendant partition, at
-- any depth (a partition may itself be partitioned) and in any
-- schema, whatever its relkind. If any partition lacks the marker
-- or carries a different one, the guard raises before the first
-- DROP and the whole transaction aborts with nothing deleted —
-- the owner must inspect and decide manually. The migration
-- creates no partitions, so in the expected state this walk finds
-- none; a partition present at rollback time is foreign to
-- ADDENDUM 19 unless the owner stamped it deliberately.
-- No CASCADE: if some other object depends on a MATCH table, the
-- drop fails and the transaction rolls back untouched.
begin;

do $$
declare v_unmarked text;
begin
  select string_agg(obj, ', ' order by obj) into v_unmarked from (
    with recursive match_partitions as (
      -- Direct partitions of MATCH partitioned tables (v8).
      select child.oid as oid, child.relname as relname,
             child.relnamespace as relnamespace,
             child.relkind as relkind, parent.relname as root_name
        from pg_inherits i
        join pg_class parent on parent.oid = i.inhparent
        join pg_namespace pn on pn.oid = parent.relnamespace
        join pg_class child on child.oid = i.inhrelid
       where pn.nspname = 'public' and parent.relkind = 'p'
         and parent.relname in ('on_match_profiles','on_match_posts',
           'on_match_matches','on_match_messages','on_match_blocks',
           'on_match_reports','on_match_notifications')
      union all
      -- Sub-partitions: a partition may itself be partitioned, so
      -- walk pg_inherits to every depth. The catalog hierarchy is
      -- a tree (one parent per partition), so this terminates.
      select child.oid, child.relname, child.relnamespace,
             child.relkind, mp.root_name
        from match_partitions mp
        join pg_inherits i on i.inhparent = mp.oid
        join pg_class child on child.oid = i.inhrelid
    )
    select 'table public.' || c.relname
           || ' (relkind ' || c.relkind::text || ')' as obj
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'public' and c.relkind::text in ('r', 'p')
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
    union all
    -- v8: every partition under a MATCH partitioned parent must
    -- carry the same marker, whatever its name, schema or
    -- relkind — dropping the parent would remove it too.
    select 'partition ' || n.nspname || '.' || mp.relname
           || ' of public.' || mp.root_name
           || ' (relkind ' || mp.relkind::text || ')'
      from match_partitions mp
      join pg_namespace n on n.oid = mp.relnamespace
     where coalesce(obj_description(mp.oid, 'pg_class'), '')
           not like 'OPEN-NOW-ADDENDUM-19-MATCH-v4%'
  ) s;
  if v_unmarked is not null then
    raise exception
      'ROLLBACK ABORTED: these objects do not carry the ADDENDUM 19 '
      'v4 provenance marker and were NOT deleted (%). They may '
      'pre-date ADDENDUM 19; owner inspection required.', v_unmarked;
  end if;
end $$;

-- Guard passed: every existing object below — and every partition
-- under a MATCH partitioned table — carries the v4 marker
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
