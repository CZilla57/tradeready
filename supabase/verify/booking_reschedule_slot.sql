-- supabase/verify/booking_reschedule_slot.sql
-- Read-only checks for 20261228_booking_reschedule_slot.sql. Run in the
-- Supabase SQL editor straight after applying it. The behavior itself is
-- proved on a throwaway Postgres by supabase/verify/local/run.sh.

-- 1. transition_booking is the new body (not the 20260920 one put back by a
-- re-run). Expect one row, true.
select p.prosrc like '%booking_slot_from_job%' as moves_the_slot
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public'
   and p.proname = 'transition_booking';

-- 2. No client role can execute any of the three. Expect ZERO rows.
select p.oid::regprocedure as function, r.rolname as role_that_can_execute
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  cross join (select rolname from pg_roles where rolname in ('anon', 'authenticated')) r
 where n.nspname = 'public'
   and p.proname in ('transition_booking', 'booking_slot_from_job', 'booking_local_to_utc')
   and has_function_privilege(r.rolname, p.oid, 'execute');

-- 3. A summer and a winter time resolve in the owner's zone.
-- Expect 2027-07-14 18:30:00 and 2027-01-14 19:30:00.
select public.booking_local_to_utc('2027-07-14', '14:30', 'America/New_York') at time zone 'UTC' as summer_utc,
       public.booking_local_to_utc('2027-01-14', '14:30', 'America/New_York') at time zone 'UTC' as winter_utc;
