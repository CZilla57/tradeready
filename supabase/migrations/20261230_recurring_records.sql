-- 20261230_recurring_records.sql
--
-- One transaction for each step of server-side recurring work
-- (backend-workers/lib/recurring/). The Worker decides what a plan needs; this
-- function applies it, together with the plan's own update, or not at all:
--
--   * It does nothing ('stale') unless the plan row is exactly the one the
--     Worker read. A plan the owner paused, edited or deleted meanwhile is
--     looked at again on the next run.
--   * A visit is moved or removed only if its row is exactly the one the
--     Worker read, and nothing is attached to it (photo, form, invoice,
--     expense, trip). Anything the owner touched stays.
--   * Removed visits are tombstones marked `planRemoved`, so a resumed plan
--     can bring them back. A visit the owner deleted has no mark and never
--     comes back.
--   * An invoice is only ever inserted, never changed or removed.
--
-- DEPLOY ORDER: apply this BEFORE deploying the Worker that calls it. Without
-- it that Worker creates no recurring work and logs an error; the app still
-- creates what is due when it is opened.
--
-- REQUIRES 20260803_local_collections_sync, 20260831_updated_at_server_authority
-- and 20260920_booking_lifecycle_rpcs. Idempotent, safe to re-run. Apply in the
-- Supabase SQL editor, then run supabase/verify/recurring_records.sql.
-- Rollback (old Worker deployed first):
--   drop function if exists public.apply_recurring_records(uuid, text, text, timestamptz, jsonb, jsonb, jsonb, jsonb);

begin;

create or replace function public.apply_recurring_records(
  p_user_id uuid,
  p_rule_table text,          -- 'recurringJobs' or 'recurringInvoices'
  p_rule_id text,
  p_rule_updated_at timestamptz,
  p_rule_data jsonb,          -- the plan's new blob, or null to leave it
  p_creates jsonb default '[]'::jsonb,  -- [{id, data}]
  p_moves jsonb default '[]'::jsonb,    -- [{id, updated_at, data}]  visits only
  p_removes jsonb default '[]'::jsonb   -- [{id, updated_at}]        visits only
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_found   integer;
  v_created integer := 0;
  v_moved   integer := 0;
  v_removed integer := 0;
  v_ids     text[];
  v_busy    text[] := '{}';
  v_more    text[];
  t         text;
begin
  if p_rule_table not in ('recurringJobs', 'recurringInvoices') then
    raise exception 'apply_recurring_records: unknown plan table %', p_rule_table;
  end if;

  -- The owner lock every write to `jobs` takes first (20260920), then rows.
  perform public.booking_take_lock(p_user_id);

  execute format('select 1 from public.%I where id = $1 and user_id = $2 and updated_at = $3 for update', p_rule_table)
    into v_found using p_rule_id, p_user_id, p_rule_updated_at;
  if v_found is null then
    return jsonb_build_object('status', 'stale', 'created', 0, 'moved', 0, 'removed', 0);
  end if;

  if p_rule_table = 'recurringInvoices' then
    insert into public.invoices (id, user_id, data, deleted)
      select c.id, p_user_id, c.data, false
        from jsonb_to_recordset(p_creates) as c(id text, data jsonb)
      on conflict (id) do nothing;
    get diagnostics v_created = row_count;
  else
    insert into public.jobs as j (id, user_id, data, deleted)
      select c.id, p_user_id, c.data, false
        from jsonb_to_recordset(p_creates) as c(id text, data jsonb)
      on conflict (id) do update
        set data = excluded.data, deleted = false
        where j.user_id = excluded.user_id and j.deleted and j.data ? 'planRemoved';
    get diagnostics v_created = row_count;

    select coalesce(array_agg(x.id), '{}') into v_ids
      from (select m.id from jsonb_to_recordset(p_moves) as m(id text)
            union all
            select r.id from jsonb_to_recordset(p_removes) as r(id text)) x;

    if cardinality(v_ids) > 0 then
      foreach t in array array['jobPhotos', 'forms', 'invoices', 'expenses', 'trips'] loop
        continue when to_regclass(format('public.%I', t)) is null;
        execute format(
          'select array_agg(distinct data ->> ''jobId'') from public.%I
            where user_id = $1 and not deleted and data ->> ''jobId'' = any($2)', t)
          into v_more using p_user_id, v_ids;
        v_busy := v_busy || coalesce(v_more, '{}');
      end loop;

      update public.jobs j
         set data = m.data
        from jsonb_to_recordset(p_moves) as m(id text, updated_at timestamptz, data jsonb)
       where j.id = m.id and j.user_id = p_user_id and j.updated_at = m.updated_at
         and not j.deleted and not (j.id = any(v_busy));
      get diagnostics v_moved = row_count;

      update public.jobs j
         set data = j.data || '{"planRemoved": true}'::jsonb, deleted = true
        from jsonb_to_recordset(p_removes) as r(id text, updated_at timestamptz)
       where j.id = r.id and j.user_id = p_user_id and j.updated_at = r.updated_at
         and not j.deleted and not (j.id = any(v_busy));
      get diagnostics v_removed = row_count;
    end if;
  end if;

  if p_rule_data is not null then
    execute format('update public.%I set data = $1 where id = $2 and user_id = $3', p_rule_table)
      using p_rule_data, p_rule_id, p_user_id;
  end if;

  return jsonb_build_object('status', 'ok', 'created', v_created, 'moved', v_moved, 'removed', v_removed);
end;
$$;

-- It trusts the owner id it is given, so only the Worker may call it.
revoke all on function public.apply_recurring_records(uuid, text, text, timestamptz, jsonb, jsonb, jsonb, jsonb) from public, anon, authenticated;
grant execute on function public.apply_recurring_records(uuid, text, text, timestamptz, jsonb, jsonb, jsonb, jsonb) to service_role;

notify pgrst, 'reload schema';

commit;
