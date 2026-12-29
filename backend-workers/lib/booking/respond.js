// backend-workers/lib/booking/respond.js
// Owner respond core (Phase 11 D2, 2026-08-07 spec §8). JWT resolution
// happens in the route wrapper; this core enforces OWNERSHIP as a 404 — a
// valid request id belonging to another user is indistinguishable from an
// unknown id (no oracle). Both actions free the reservation:
//   resolve_reschedule — the owner has re-scheduled the job in the app (the
//     job's own schedule is the busy-ness truth now) → status confirmed. The
//     RPC moves the booking's slot to the job's schedule in the same
//     transaction (20261228_booking_reschedule_slot.sql) and returns it; the
//     customer is emailed that time, never one read from this request's body.
//   decline — owner rejects/cancels the booking → status declined + a
//     plain-wording email to the customer when an address is on file.

const {
  fetchRequestById,
  patchBookingRequest,
  updateReservationStatus,
  transitionBooking,
  fetchSettingsData,
  fetchJobRowForProof,
  proofMatchesJob,
} = require('./store.js');

const SENDER = 'TradeReady <leads@gettradereadyapp.com>';
const BOOKING_MANAGE_PAGE = 'https://gettradereadyapp.com/booking.html';
const DATE_RE = /^\d{4}-\d{2}-\d{2}$/;
const TIME_RE = /^([01]\d|2[0-3]):[0-5]\d$/;

const TRANSITIONS = {
  resolve_reschedule: { from: ['reschedule_requested'], to: 'confirmed', email: 'reschedule' },
  decline: { from: ['booked', 'confirmed', 'reschedule_requested'], to: 'declined', email: 'decline' },
};

function buildDeclineEmail({ to, request }) {
  const when = request.slot ? `${request.slot.date} at ${request.slot.start}` : 'your requested time';
  return {
    from: SENDER,
    to,
    subject: `About your appointment on ${request.slot ? request.slot.date : 'file'}`,
    text: [
      `Hi ${request.name || 'there'},`,
      ``,
      `Unfortunately the appointment you booked for ${when} can't go ahead as scheduled.`,
      `The business will reach out if a new time is possible, or you can rebook from their booking link.`,
      ``,
      `— TradeReady, on behalf of the business`,
    ].join('\n'),
  };
}

// Owner-local labels, formatted from the slot's own date and time strings so
// no server or viewer timezone can shift them (same rule as booking.html).
function slotDateLabel(date) {
  const [y, m, d] = date.split('-').map(Number);
  return new Date(Date.UTC(y, m - 1, d)).toLocaleDateString('en-US', {
    timeZone: 'UTC', weekday: 'long', month: 'long', day: 'numeric', year: 'numeric',
  });
}

function slotTimeLabel(time) {
  const h = Number(time.slice(0, 2));
  return `${h % 12 === 0 ? 12 : h % 12}:${time.slice(3)} ${h >= 12 ? 'PM' : 'AM'}`;
}

function sameTime(a, b) {
  return !!a && !!b && a.date === b.date && a.start === b.start;
}

// `slot` is the committed slot the RPC returned. An owner may also resolve a
// request by keeping the original time, so the wording follows whether it moved.
function buildRescheduleEmail({ to, request, slot, businessName }) {
  const business = String(businessName || '').replace(/\s+/g, ' ').trim().slice(0, 120);
  const moved = !sameTime(request.slot, slot);
  const day = slotDateLabel(slot.date);
  const lines = [
    `Hi ${request.name || 'there'},`,
    ``,
    moved
      ? `Your appointment with ${business || 'the business'} has been moved. The new time is:`
      : `Your appointment with ${business || 'the business'} is confirmed for its original time:`,
    ``,
    day,
    `${slotTimeLabel(slot.start)} – ${slotTimeLabel(slot.end)}`,
    `Local time at the business (${slot.timeZone})`,
  ];
  if (moved) {
    lines.push(``, `If you added the old time to your calendar, please update it.`);
  }
  if (request.manageToken) {
    lines.push(
      ``,
      `See your booking, add it to your calendar, or ask for a different time:`,
      `${BOOKING_MANAGE_PAGE}?m=${encodeURIComponent(request.manageToken)}`
    );
  }
  lines.push(``, `— TradeReady, on behalf of ${business || 'the business'}`);
  return {
    from: SENDER,
    to,
    subject: `Your appointment is ${moved ? 'now' : 'confirmed for'} ${day} at ${slotTimeLabel(slot.start)}`,
    text: lines.join('\n'),
  };
}

async function respondCore(env, { userId, requestId, action, nowMs, scheduleProof }) {
  const t = TRANSITIONS[action];
  if (!t) return { status: 400, body: { error: 'Invalid action.' } };
  if (!requestId || typeof requestId !== 'string') {
    return { status: 400, body: { error: 'Missing request id.' } };
  }

  let row;
  try {
    row = await fetchRequestById(env, requestId);
  } catch (err) {
    console.error('[booking/respond] fetch failed:', err.message);
    return { status: 500, body: { error: 'Database error' } };
  }
  if (!row || row.user_id !== userId || !row.data) {
    return { status: 404, body: { error: 'Not found' } };
  }

  const current = row.data.status;
  // Retry/response-loss semantics (§2.2, verbatim): a retry after a COMMITTED
  // transition gets 409 invalid_state with the current status echoed — the
  // CLIENT (8.07) maps status == intended target to success ("not server
  // magic"). The server guarantee is no-write / no-email on 409, so a
  // retried POST can never duplicate a transition, history entry, or the
  // decline email.
  if (!t.from.includes(current)) {
    // Additive `status` echo (§2.2); old clients matching on `error` are
    // unaffected.
    return { status: 409, body: { error: 'invalid_state', status: current } };
  }

  const entry = { at: new Date(nowMs).toISOString(), actor: 'owner', event: action };

  // Replacement-schedule publication proof (§7 steps 2–3): a native
  // resolve_reschedule carries {jobId, updatedAt, date, start} proving the
  // revised job schedule was durably published. A superseding schedule edit
  // after proof generation REFUSES with schedule_changed and the hold is NOT
  // released. Calls WITHOUT proof are legacy RN calls (limitation L2,
  // accepted for compat): the transition proceeds unverified and is logged.
  const proof = action === 'resolve_reschedule' ? normalizeProof(scheduleProof) : null;
  if (action === 'resolve_reschedule' && !proof) {
    console.warn('[booking/respond] proof-less resolve_reschedule (legacy L2) — proceeding unverified');
  }

  // G2 atomic transition (8.04, §2.2): guarded write + reservation release +
  // exactly one history entry in ONE server transaction. Only the history
  // entry crosses into the RPC — never a whole-blob replay (§2.6).
  try {
    const stepped = await transitionBooking(env, {
      request_id: row.data.id,
      owner_id: userId,
      manage_token: null,
      expected: t.from,
      target: t.to,
      history: entry,
      release: true,
      proof,
    });
    if (!stepped.unavailable) {
      if (!stepped.out.ok) {
        if (stepped.out.error === 'invalid_state') {
          return { status: 409, body: { error: 'invalid_state', status: stepped.out.status } };
        }
        if (stepped.out.error === 'schedule_changed') {
          return { status: 409, body: { error: 'schedule_changed', status: stepped.out.status } };
        }
        if (stepped.out.error === 'not_found') {
          return { status: 404, body: { error: 'Not found' } };
        }
        console.error('[booking/respond] transition failed:', stepped.out.error);
        return { status: 500, body: { error: 'Database error' } };
      }
      // Exactly-once customer email per COMMITTED transition: 409 replays
      // return before this point (no write, no email), so a retried POST
      // cannot send a duplicate native notification email. 8.07 maps a 409
      // whose echoed status equals the intended target to success.
      if (t.email === 'decline') await sendDeclineEmail(env, row.data);
      if (t.email === 'reschedule') {
        await sendRescheduleEmail(env, { userId, request: row.data, slot: stepped.out.slot, verified: !!proof });
      }
      return { status: 200, body: { ok: true, status: t.to } };
    }
    // Function not deployed yet: legacy split path below, byte-identical to
    // the pre-8.04 behavior (dual-read compat, §10 step 3).
  } catch (err) {
    console.error('[booking/respond] transition RPC failed:', err.message);
    return { status: 500, body: { error: 'Database error' } };
  }

  if (proof) {
    let jobRow;
    try {
      jobRow = await fetchJobRowForProof(env, userId, proof.jobId);
    } catch (err) {
      console.error('[booking/respond] proof fetch failed:', err.message);
      return { status: 500, body: { error: 'Database error' } };
    }
    if (!proofMatchesJob(jobRow, proof)) {
      return { status: 409, body: { error: 'schedule_changed', status: current } };
    }
  }

  const nextData = {
    ...row.data,
    status: t.to,
    history: [
      ...(row.data.history || []),
      entry,
    ],
  };

  try {
    await updateReservationStatus(env, row.data.id, 'cancelled');
    await patchBookingRequest(env, row.id, nextData, nowMs);
  } catch (err) {
    console.error('[booking/respond] write failed:', err.message);
    return { status: 500, body: { error: 'Database error' } };
  }

  // This path predates the RPCs and cannot move the slot atomically, so a
  // resolve here sends no email: the booking page still shows the old time.
  if (t.email === 'decline') await sendDeclineEmail(env, row.data);

  return { status: 200, body: { ok: true, status: t.to } };
}

async function sendDeclineEmail(env, request) {
  if (!request.email) return;
  await sendCustomerEmail(env, buildDeclineEmail({ to: request.email, request }));
}

// Only ever announces the slot the database committed. No usable `slot` in the
// envelope means 20261228_booking_reschedule_slot.sql is not applied, or the
// job has no date and start: the booking page still shows the old time, so an
// email would contradict it. An unverified (proof-less) resolve whose slot did
// not move may only mean the job's new time has not synced yet, so it is not
// announced as "confirmed for its original time" either.
async function sendRescheduleEmail(env, { userId, request, slot, verified }) {
  if (!isUsableSlot(slot)) {
    console.warn('[booking/respond] resolve_reschedule returned no new slot — customer not emailed');
    return;
  }
  if (!verified && sameTime(request.slot, slot)) return;
  if (!request.email || !env.RESEND_API_KEY) return;
  let businessName = '';
  try {
    businessName = (await fetchSettingsData(env, userId))?.businessName;
  } catch (err) {
    // The new time matters more than the name: send without it.
    console.error('[booking/respond] business name fetch failed:', err.message);
  }
  await sendCustomerEmail(env, buildRescheduleEmail({ to: request.email, request, slot, businessName }));
}

function isUsableSlot(slot) {
  return !!slot && DATE_RE.test(slot.date) && TIME_RE.test(slot.start) && TIME_RE.test(slot.end) && !!slot.timeZone;
}

// Customer email transport: fire-and-forget, at most once per committed
// transition (the caller guarantees single execution). No Resend key → silent
// success; a failed send is logged, never retried here (retrying a send after
// an unknown outcome could duplicate the email).
async function sendCustomerEmail(env, message) {
  if (!env.RESEND_API_KEY) return;
  try {
    const r = await fetch('https://api.resend.com/emails', {
      method: 'POST',
      headers: { Authorization: `Bearer ${env.RESEND_API_KEY}`, 'Content-Type': 'application/json' },
      body: JSON.stringify(message),
    });
    if (!r.ok) throw new Error(`Resend ${r.status}`);
  } catch (err) {
    console.error('[booking/respond] customer email failed:', err.message);
  }
}

// Strict-shape proof normalization: anything not carrying the exact
// {jobId, updatedAt, date, start} fields is NOT a proof (legacy L2 path),
// never a partial verification.
function normalizeProof(p) {
  if (!p || typeof p !== 'object') return null;
  if (typeof p.jobId !== 'string' || !p.jobId) return null;
  if (typeof p.updatedAt !== 'string' || !p.updatedAt) return null;
  if (typeof p.date !== 'string' || typeof p.start !== 'string') return null;
  return { jobId: p.jobId, updatedAt: p.updatedAt, date: p.date, start: p.start };
}

module.exports = { respondCore, buildDeclineEmail, buildRescheduleEmail };
