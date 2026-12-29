// What one recurring-job plan needs on the calendar. Pure: rows in, changes
// out; apply_recurring_records (20261230_recurring_records.sql) applies them.
//
// The plan's own dates keep the meaning the app gives them: `occurrenceCount`
// and `nextDueDate` cover visits due through today. Visits after today, up to
// 60 days ahead, are worked out from there each time, so a phone that saves an
// older copy of the plan can never cause a second visit.
//
// Keys the server adds (the app keeps keys it doesn't know):
//   plan.visitPlan  { through, key }  what was last worked out: visits exist
//                   through that date for a plan with that key. The app's
//                   offline generator leaves those dates alone.
//   job.planVisit   fingerprint of the visit as the server wrote it. While it
//                   still matches, the owner hasn't changed the visit.
//   job.planRemoved on a deleted row: the plan removed it, not the owner.

const { addDays, isEnded, isUsableRule, nextDate, sha, visitId } = require('./schedule');

const LOOKAHEAD_DAYS = 60;
// Overdue visits created per plan and run; the rest follow on the next run.
const MAX_OVERDUE_PER_RUN = 60;

const COPIED = [
  'customerId', 'customerName', 'title', 'description', 'address', 'estimateTotal', 'laborHours', 'laborRate',
  'materials', 'materialMarkup', 'overhead', 'margin', 'notes',
];
const COPIED_IF_SET = ['jobCosts', 'pricingInputs', 'propertyId'];
// A merged or renamed customer, or a property filled in, is not an edit.
const NOT_AN_EDIT = new Set(['planVisit', 'customerId', 'customerName', 'propertyId']);

function canonical(value) {
  if (Array.isArray(value)) return value.map(canonical);
  if (!value || typeof value !== 'object') return value;
  return Object.fromEntries(
    Object.keys(value).filter((k) => value[k] !== null && value[k] !== undefined).sort().map((k) => [k, canonical(value[k])])
  );
}

function fingerprint(job) {
  return sha(JSON.stringify(canonical(Object.fromEntries(Object.entries(job).filter(([k]) => !NOT_AN_EDIT.has(k))))), 16);
}

const stamped = (job) => ({ ...job, planVisit: fingerprint(job) });
const isUnedited = (job) => typeof job.planVisit === 'string' && job.planVisit === fingerprint(job);

function buildVisit(rule, { userId, occurrence, date, today }) {
  const job = {
    id: visitId(userId, rule.id, occurrence),
    status: 'scheduled',
    scheduledDate: date,
    createdAt: today,
    recurringJobId: rule.id,
    occurrenceNumber: occurrence,
  };
  for (const key of COPIED) job[key] = rule[key];
  for (const key of COPIED_IF_SET) if (rule[key] !== undefined && rule[key] !== null) job[key] = rule[key];
  return stamped(job);
}

const isActive = (row) => !row.deleted && row.data.isActive === true;

function planKey(row) {
  const r = row.data;
  return [isActive(row) ? 'on' : 'off', r.cadence, r.endCondition, r.endCount ?? '', r.endDate ?? '', r.anchorDay ?? '',
    r.occurrenceCount, r.nextDueDate].join('|');
}

function needsVisits(row, today) {
  const last = row.data.visitPlan;
  if (!last || last.key !== planKey(row)) return true;
  return isActive(row) && (!last.through || last.through < addDays(today, LOOKAHEAD_DAYS) || row.data.nextDueDate <= today);
}

// row: the plan ({ id, user_id, data, deleted }); jobRows: every row made from
// it, deleted ones included. → { creates, moves, removes, ruleData }
function planVisits({ row, jobRows, today }) {
  const userId = row.user_id;
  const rule = { ...row.data, id: row.id };
  const creates = [];
  const moves = [];
  const removes = [];

  const byOccurrence = new Map();
  for (const job of jobRows) {
    if (!job.data) continue;
    const n = job.data.occurrenceNumber;
    if (!byOccurrence.has(n)) byOccurrence.set(n, []);
    byOccurrence.get(n).push(job);
  }
  // A visit the plan has already counted was due, even if that day hasn't
  // begun where the server thinks the owner is.
  const isUpcoming = (job) => !job.deleted && job.data.scheduledDate > today &&
    job.data.occurrenceNumber > row.data.occurrenceCount && isUnedited(job.data);

  // Makes sure occurrence `n` is on `date`, unless the owner changed, moved or
  // deleted it.
  const wanted = new Set();
  const want = (n, date) => {
    wanted.add(n);
    const rows = byOccurrence.get(n) || [];
    const live = rows.filter((job) => !job.deleted);
    if (live.length) {
      for (const job of live) {
        if (isUpcoming(job) && job.data.scheduledDate !== date) {
          moves.push({ id: job.id, updated_at: job.updated_at, data: stamped({ ...job.data, scheduledDate: date }) });
        }
      }
    } else if (rows.every((job) => job.data.planRemoved === true)) {
      const data = buildVisit(rule, { userId, occurrence: n, date, today });
      creates.push({ id: data.id, data });
    }
  };
  const removeTheRest = () => {
    for (const [n, rows] of byOccurrence) {
      if (wanted.has(n)) continue;
      for (const job of rows) if (isUpcoming(job)) removes.push({ id: job.id, updated_at: job.updated_at });
    }
  };
  const finish = (through) => {
    const data = { ...row.data };
    for (const key of ['occurrenceCount', 'nextDueDate', 'isActive']) data[key] = rule[key];
    if (rule.lastGeneratedDate !== undefined) data.lastGeneratedDate = rule.lastGeneratedDate;
    data.visitPlan = { through, key: planKey({ ...row, data }) };
    return { creates, moves, removes, ruleData: data };
  };

  if (!isActive(row)) {
    removeTheRest();
    return finish(null);
  }

  const advance = (state, n) => {
    const next = nextDate(state.nextDueDate, state.cadence, state.anchorDay);
    state.occurrenceCount = n;
    state.lastGeneratedDate = state.nextDueDate;
    state.nextDueDate = next;
  };

  // Due through today: these count, and the plan moves past them.
  let steps = 0;
  while (rule.nextDueDate <= today && !isEnded(rule)) {
    if (steps++ >= MAX_OVERDUE_PER_RUN) {
      const partial = finish(null);
      partial.ruleData.visitPlan = null; // not worked out yet: next run goes on
      return partial;
    }
    const n = rule.occurrenceCount + 1;
    want(n, rule.nextDueDate);
    advance(rule, n);
  }
  if (isEnded(rule)) {
    rule.isActive = false;
    removeTheRest();
    return finish(null);
  }

  // The next 60 days, from a copy: the plan itself stays where it is.
  const through = addDays(today, LOOKAHEAD_DAYS);
  const ahead = { ...rule };
  // One day further is kept but not created: the phone's day can be a day
  // ahead of the server's, and a visit it asked for must not come and go.
  while (ahead.nextDueDate <= addDays(through, 1) && !isEnded(ahead)) {
    const n = ahead.occurrenceCount + 1;
    if (ahead.nextDueDate <= through) want(n, ahead.nextDueDate);
    else wanted.add(n);
    advance(ahead, n);
  }
  removeTheRest();
  return finish(through);
}

// A plan row this can work with: a removed or paused one only needs its keys.
const isUsablePlan = (row) => !!row.data && typeof row.data === 'object' &&
  (!isActive(row) || (isUsableRule(row.data) && COPIED.every((key) => row.data[key] !== undefined && row.data[key] !== null)));

module.exports = { LOOKAHEAD_DAYS, MAX_OVERDUE_PER_RUN, buildVisit, fingerprint, isUnedited, isUsablePlan, needsVisits, planVisits };
