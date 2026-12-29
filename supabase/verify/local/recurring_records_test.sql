-- THROWAWAY local Postgres only. Exercises apply_recurring_records
-- (20261230_recurring_records.sql). Needs bootstrap.sql, 20260831,
-- 20260920_booking_lifecycle_rpcs and 20261230 applied, plus the `invoices`,
-- `recurringJobs` and `recurringInvoices` tables. Raises on the first failure.
\set ON_ERROR_STOP 1
insert into auth.users(id) values ('11111111-1111-1111-1111-111111111111'), ('22222222-2222-2222-2222-222222222222');
insert into public."recurringJobs"(id, user_id, data) values ('r.1', '11111111-1111-1111-1111-111111111111', '{"isActive":true}');
insert into public."recurringInvoices"(id, user_id, data) values ('ri', '11111111-1111-1111-1111-111111111111', '{"n":1}');

do $$
declare
  me uuid := '11111111-1111-1111-1111-111111111111';
  other uuid := '22222222-2222-2222-2222-222222222222';
  r jsonb; v timestamptz; before timestamptz;
begin
  select updated_at into v from public."recurringJobs" where id = 'r.1';
  r := public.apply_recurring_records(me, 'recurringJobs', 'r.1', v, '{"isActive":true,"visitPlan":{}}',
    '[{"id":"a","data":{"d":1}},{"id":"b","data":{"d":1}},{"id":"c","data":{"d":1}},{"id":"d","data":{"d":1}}]');
  assert r = '{"status":"ok","created":4,"moved":0,"removed":0}', r::text;
  assert (select data ? 'visitPlan' from public."recurringJobs" where id = 'r.1'), 'plan updated';

  -- The version just used is old now; nothing may happen.
  r := public.apply_recurring_records(me, 'recurringJobs', 'r.1', v - interval '1 second', '{"bad":1}', '[{"id":"z","data":{}}]');
  assert r->>'status' = 'stale', r::text;
  assert not exists (select 1 from public.jobs where id = 'z'), 'stale creates nothing';
  r := public.apply_recurring_records(other, 'recurringJobs', 'r.1', (select updated_at from public."recurringJobs" where id = 'r.1'), '{"bad":1}');
  assert r->>'status' = 'stale', 'another owner cannot touch the plan';

  -- a: free. b: has a photo. c: read before the owner changed it. d: owner deleted.
  insert into public.forms(id, user_id, data) values ('f', me, '{"jobId":"b"}');
  update public.jobs set deleted = true where id = 'd';
  select updated_at into v from public."recurringJobs" where id = 'r.1';
  r := public.apply_recurring_records(me, 'recurringJobs', 'r.1', v, null, '[{"id":"d","data":{"d":2}}]', '[]',
    (select jsonb_agg(jsonb_build_object('id', id, 'updated_at', case when id = 'c' then updated_at - interval '1 second' else updated_at end))
       from public.jobs where id in ('a','b','c')));
  assert r = '{"status":"ok","created":0,"moved":0,"removed":1}', r::text;
  assert (select deleted and data->>'planRemoved' = 'true' and data->>'d' = '1' from public.jobs where id = 'a'), 'a removed and marked';
  assert (select bool_and(not deleted) from public.jobs where id in ('b','c')), 'b and c stay';
  assert (select deleted and not data ? 'planRemoved' from public.jobs where id = 'd'), 'owner-deleted stays deleted';

  -- Move c; bring a back; a foreign row with the same id is never taken over.
  insert into public.jobs(id, user_id, data, deleted) values ('x', other, '{"planRemoved":true}', true);
  r := public.apply_recurring_records(me, 'recurringJobs', 'r.1', v, null, '[{"id":"a","data":{"d":3}},{"id":"x","data":{"d":3}}]',
    (select jsonb_agg(jsonb_build_object('id', id, 'updated_at', updated_at, 'data', '{"d":9}'::jsonb)) from public.jobs where id in ('b','c')));
  assert r = '{"status":"ok","created":1,"moved":1,"removed":0}', r::text;
  assert (select not deleted and data = '{"d":3}' from public.jobs where id = 'a'), 'a is back';
  assert (select user_id = other and deleted from public.jobs where id = 'x'), 'x untouched';

  -- Invoices: insert only.
  insert into public.invoices(id, user_id, data) values ('i1', me, '{"keep":1}');
  select updated_at into v from public."recurringInvoices" where id = 'ri';
  r := public.apply_recurring_records(me, 'recurringInvoices', 'ri', v, '{"n":2}', '[{"id":"i1","data":{}},{"id":"i2","data":{"q":1}}]');
  assert r = '{"status":"ok","created":1,"moved":0,"removed":0}', r::text;
  assert (select data = '{"keep":1}' from public.invoices where id = 'i1'), 'existing invoice kept';
  assert (select data = '{"n":2}' from public."recurringInvoices" where id = 'ri'), 'invoice plan advanced';

  begin
    perform public.apply_recurring_records(me, 'customers', 'x', now(), null);
    assert false, 'unknown table refused';
  exception when raise_exception then null;
  end;
end $$;
select 'recurring_records: all checks passed';
