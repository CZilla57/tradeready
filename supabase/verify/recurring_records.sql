-- READ ONLY. Checks 20261230_recurring_records.sql is in place.
-- Run in the Supabase SQL editor after applying it. No rows back = all good.
with f as (
  select to_regprocedure('public.apply_recurring_records(uuid,text,text,timestamptz,jsonb,jsonb,jsonb,jsonb)') as fn
)
select 'function apply_recurring_records is missing' as problem from f where fn is null
union all
select 'customers or app users can call apply_recurring_records' from f
 where fn is not null and (has_function_privilege('anon', fn, 'execute') or has_function_privilege('authenticated', fn, 'execute'))
union all
select 'the server cannot call apply_recurring_records' from f
 where fn is not null and not has_function_privilege('service_role', fn, 'execute');
