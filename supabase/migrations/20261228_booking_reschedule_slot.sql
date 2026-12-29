-- 20261228_booking_reschedule_slot.sql
--
-- A resolved reschedule now moves the booking's own slot.
--
-- BUG: when the owner moved the job and tapped "I've rescheduled it",
-- transition_booking (20260920) changed only the request's status and history.
-- `data.slot` kept the original time, and the customer's booking page and .ics
-- file both read `data.slot`, so they said Confirmed at the OLD date.
--
-- FIX: on an owner's reschedule_requested -> confirmed step, transition_booking
-- also writes `data.slot` from the job's schedule, in the same transaction and
-- under the same owner lock (jobs writes are fenced by it, 20260920), and
-- returns the new slot as `slot` in its envelope. Nothing else about the
-- function changes: same signature, credentials, proof check, errors, lock
-- order, and release-before-patch order. The body below is the 20260920 body
-- plus the blocks marked NEW (20261228).
--
-- Additive: two new helper functions and one replaced function. No table,
-- column, policy or existing row changes. Bookings resolved before this runs
-- keep their old slot.
--
-- DEPLOY ORDER: either way round is safe.
--   * This first, old Worker: page and .ics are right, no email yet.
--   * New Worker first, without this: the envelope has no `slot`, so the Worker
--     behaves as before and sends no email.
--
-- REQUIRES 20260920_booking_lifecycle_rpcs.sql. RE-RUNNING THAT FILE LATER
-- PUTS THE OLD FUNCTION BACK: run this one again after it.
-- Rollback: re-run 20260920, then
--   drop function if exists public.booking_slot_from_job(uuid, text, text);
--   drop function if exists public.booking_local_to_utc(text, text, text);
-- Idempotent, safe to re-run. Apply in the Supabase SQL editor, then run
-- supabase/verify/booking_reschedule_slot.sql.

-- ── helpers ────────────────────────────────────────────────────────────────

-- Owner-local date + time -> UTC instant, by the same rules as zonedTimeToUtc
-- in backend-workers/lib/booking/availability.js: a time repeated when clocks
-- go back is its FIRST occurrence (Postgres alone picks the second). One
-- difference: a time skipped when clocks go forward has no JS answer, but the
-- owner did put the job there, so it takes Postgres's reading (the same moment
-- by the old offset). NULL for a bad date, time or zone name.
create or replace function public.booking_local_to_utc(p_date text, p_time text, p_zone text)
returns timestamptz
language plpgsql stable
set search_path = pg_catalog, public
as $$
declare
  v_local timestamp;
  v_at timestamptz;
  v_shift interval;
begin
  if p_date !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
     or p_time !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
     or nullif(p_zone, '') is null then
    return null;
  end if;
  v_local := (p_date || ' ' || p_time)::timestamp;
  v_at := v_local at time zone p_zone;
  -- Clocks go back by an hour nearly everywhere, by 30 minutes on Lord Howe.
  foreach v_shift in array array[interval '1 hour', interval '30 minutes'] loop
    if (v_at - v_shift) at time zone p_zone = v_local then
      return v_at - v_shift;
    end if;
  end loop;
  return v_at;
exception
  when data_exception then -- class 22: no such date, or unknown zone name
    return null;
end;
$$;

-- The booking slot a job's current schedule describes, in the shape reserve.js
-- writes: {date, start, end, timeZone, startUtc, endUtc}. The zone is the
-- owner's current one (settings), because that is the zone the job's local
-- times are in; the booking's own zone is the fallback. NULL when the job is
-- missing, deleted, or has no usable date and start.
create or replace function public.booking_slot_from_job(p_user_id uuid, p_job_id text, p_fallback_zone text)
returns jsonb
language plpgsql stable
set search_path = pg_catalog, public
as $$
declare
  v_job jsonb;
  v_zone text;
  v_date text;
  v_start text;
  v_end text;
  v_start_min integer;
  v_end_min integer;
  v_labor numeric;
  v_start_utc timestamptz;
  v_end_utc timestamptz;
begin
  select j.data into v_job
    from public.jobs j
   where j.id = p_job_id
     and j.user_id = p_user_id
     and coalesce(j.deleted, false) = false;
  if v_job is null then
    return null;
  end if;
  v_date := v_job ->> 'scheduledDate';
  v_start := v_job ->> 'scheduledStartTime';
  v_end := v_job ->> 'scheduledEndTime';

  select s.data -> 'schedule' ->> 'timeZone' into v_zone
    from public.settings s
   where s.user_id = p_user_id;
  v_start_utc := public.booking_local_to_utc(v_date, v_start, v_zone);
  if v_start_utc is null then
    v_zone := p_fallback_zone;
    v_start_utc := public.booking_local_to_utc(v_date, v_start, v_zone);
  end if;
  if v_start_utc is null then
    return null;
  end if;

  v_start_min := public.booking_to_minutes(v_start);
  if coalesce(v_end, '') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
     or public.booking_to_minutes(v_end) <= v_start_min then
    -- No usable end: the blockWindow rule claim_booking_slot uses,
    -- max(laborHours, 1h), kept inside the day ("24:00" is not a slot time).
    v_labor := case when coalesce(v_job ->> 'laborHours', '') ~ '^[0-9]+(\.[0-9]+)?$'
      then (v_job ->> 'laborHours')::numeric else 0 end;
    v_end_min := least(v_start_min + greatest(v_labor, 1) * 60, 1439)::integer;
    v_end := lpad((v_end_min / 60)::text, 2, '0') || ':' || lpad((v_end_min % 60)::text, 2, '0');
  end if;
  v_end_utc := public.booking_local_to_utc(v_date, v_end, v_zone);
  if v_end_utc is null or v_end_utc <= v_start_utc then
    v_end_utc := v_start_utc
      + make_interval(mins => greatest(public.booking_to_minutes(v_end) - v_start_min, 1));
  end if;

  return jsonb_build_object(
    'date', v_date,
    'start', v_start,
    'end', v_end,
    'timeZone', v_zone,
    'startUtc', to_char(v_start_utc at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'endUtc', to_char(v_end_utc at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
  );
end;
$$;

-- ── G2: atomic lifecycle transition (20260920 body + slot) ─────────────────

create or replace function public.transition_booking(
  p_request_id text,
  p_owner_id uuid,
  p_manage_token text,
  p_expected text[],
  p_target text,
  p_history jsonb,
  p_release boolean,
  p_proof jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_row record;
  v_owner uuid;
  v_current text;
  v_data jsonb;
  v_hist jsonb;
  v_job record;
  v_slot jsonb;
begin
  if public.booking_is_client_caller() then
    return jsonb_build_object('ok', false, 'error', 'forbidden');
  end if;

  if (p_owner_id is null) = (p_manage_token is null) then
    return jsonb_build_object('ok', false, 'error', 'invalid_args');
  end if;

  -- Owner lock BEFORE any row lock (§2.3, P12-025). The customer path only has
  -- the request id, so learn the owner with a plain read (no row lock), take
  -- the owner lock, then re-read the row FOR UPDATE under it. No lock is ever
  -- held across the JS boundary — the whole function is one txn.
  select r.user_id into v_owner
    from public."bookingRequests" r
   where r.id = p_request_id
     and coalesce(r.deleted, false) = false;
  if v_owner is null then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  perform public.booking_take_lock(v_owner);

  -- Authoritative read under the owner lock (covers a writer that committed
  -- between the lookup and the lock grant).
  select r.user_id, r.data into v_row
    from public."bookingRequests" r
   where r.id = p_request_id
     and coalesce(r.deleted, false) = false
     for update;
  if v_row.user_id is null or v_row.user_id is distinct from v_owner then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  -- Credential gate with owner-404 isolation (foreign = unknown, no oracle):
  -- owner path checks user_id, customer path checks the per-booking capability.
  if p_owner_id is not null then
    if v_row.user_id is distinct from p_owner_id then
      return jsonb_build_object('ok', false, 'error', 'not_found');
    end if;
  else
    if (v_row.data ->> 'manageToken') is distinct from p_manage_token then
      return jsonb_build_object('ok', false, 'error', 'not_found');
    end if;
  end if;

  -- Expected-state predicate IN the statement's transaction (§2.2): zero
  -- match → 409 with current status echoed for refresh-free reconciliation.
  v_current := v_row.data ->> 'status';
  if not (v_current = any (p_expected)) then
    return jsonb_build_object('ok', false, 'error', 'invalid_state', 'status', v_current);
  end if;

  -- Replacement-schedule publication proof (§7 steps 2–3): the job blob must
  -- still carry (date, start) with updated_at >= proof.updatedAt, else 409
  -- schedule_changed and the hold is NOT released. NULL proof = legacy call
  -- (L2 compat gap, accepted): transition proceeds unverified.
  if p_proof is not null then
    select j.data, j.updated_at into v_job
      from public.jobs j
     where j.id = (p_proof ->> 'jobId')
       and j.user_id = v_row.user_id
       and coalesce(j.deleted, false) = false;
    if v_job.data is null
       or (v_job.data ->> 'scheduledDate') is distinct from (p_proof ->> 'date')
       or (v_job.data ->> 'scheduledStartTime') is distinct from (p_proof ->> 'start')
       or v_job.updated_at < (p_proof ->> 'updatedAt')::timestamptz then
      return jsonb_build_object('ok', false, 'error', 'schedule_changed', 'status', v_current);
    end if;
  end if;

  -- Order: release the reservation BEFORE patching the request (G2-09 pinned
  -- order — if the patch below failed, the slot is merely re-offerable early;
  -- the reverse could show a terminal status while the slot stays held).
  if p_release then
    update public.booking_reservations
       set status = 'cancelled'
     where request_id = p_request_id
       and status = 'booked';
  end if;

  -- Server-authored patch: status flip + exactly ONE appended history entry.
  -- Unknown/concurrent blob fields survive (merge, never whole-doc replace).
  v_hist := v_row.data -> 'history';
  -- A request without a history field (NULL here) starts a fresh array; NULL ||
  -- entry would otherwise write `history: null`.
  if v_hist is null or jsonb_typeof(v_hist) <> 'array' then
    v_hist := '[]'::jsonb;
  end if;
  v_data := v_row.data || jsonb_build_object(
    'status', p_target,
    'history', v_hist || p_history
  );

  -- NEW (20261228): the owner resolved a reschedule, so the job's schedule is
  -- the appointment now. The proof only says WHICH job was checked above; the
  -- date and times written here are read back from the job row. A proof-less
  -- (legacy L2) call uses the job this booking was converted to. NULL (no job,
  -- or a job with no date/start) leaves the old slot and returns no `slot`, so
  -- the Worker sends no email about a time nobody can vouch for.
  if p_owner_id is not null
     and v_current = 'reschedule_requested'
     and p_target = 'confirmed' then
    v_slot := public.booking_slot_from_job(
      v_owner,
      coalesce(p_proof ->> 'jobId', nullif(v_row.data ->> 'convertedJobId', ''), 'jbk_' || p_request_id),
      v_row.data -> 'slot' ->> 'timeZone'
    );
    if v_slot is not null then
      -- Merge, so a slot field this function does not know survives.
      v_data := v_data || jsonb_build_object('slot',
        case when jsonb_typeof(v_row.data -> 'slot') = 'object'
          then v_row.data -> 'slot' else '{}'::jsonb end || v_slot);
    end if;
  end if;

  update public."bookingRequests"
     set data = v_data
   where id = p_request_id;

  if v_slot is not null then
    return jsonb_build_object('ok', true, 'status', p_target, 'slot', v_data -> 'slot');
  end if;
  return jsonb_build_object('ok', true, 'status', p_target);
end;
$$;

revoke all on function public.transition_booking(text, uuid, text, text[], text, jsonb, boolean, jsonb) from public, anon, authenticated;
grant execute on function public.transition_booking(text, uuid, text, text[], text, jsonb, boolean, jsonb) to service_role;

-- Helpers are server-only, like the 20260920 ones: Supabase grants EXECUTE on
-- new public functions to anon/authenticated, so name the roles.
revoke all on function public.booking_local_to_utc(text, text, text) from public, anon, authenticated;
grant execute on function public.booking_local_to_utc(text, text, text) to service_role;
revoke all on function public.booking_slot_from_job(uuid, text, text) from public, anon, authenticated;
grant execute on function public.booking_slot_from_job(uuid, text, text) to service_role;
