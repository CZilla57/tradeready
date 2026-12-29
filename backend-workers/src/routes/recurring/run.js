// POST /api/recurring/run { timeZone? } — runs the signed-in owner's recurring
// plans now, so a new, changed, paused or deleted plan shows on the calendar
// without waiting for the 15-minute run. The app calls it after the plan has
// synced. → { changed }: whether there is anything new to sync.

import { appCors, jsonBody } from '../../appCors.js';
import { resolveOwner } from '../autopay/ownerAuth.js';
import { createRateLimiter } from '../../../lib/guards.js';
import { runRecurring } from '../../../lib/recurring/runRecurring.js';

const allow = createRateLimiter({ limit: 10 });

export function createRecurringRunHandler({ run = runRecurring } = {}) {
  return async function recurringRunHandler(c) {
    appCors(c, 'POST, OPTIONS');
    if (c.req.method === 'OPTIONS') return c.body(null, 200);
    if (c.req.method !== 'POST') return c.json({ error: 'Method not allowed' }, 405);
    try {
      const owner = await resolveOwner(c);
      if (!owner.userId) return c.json(owner.body, owner.status);
      if (!allow(owner.userId)) return c.json({ error: 'Too many requests. Please wait a moment.' }, 429);
      const { timeZone } = (await jsonBody(c)) || {};
      const counts = await run(c.env, { userId: owner.userId, timeZone: typeof timeZone === 'string' ? timeZone.slice(0, 64) : null });
      return c.json({ changed: counts.plans > 0 }, 200);
    } catch (err) {
      console.error('[run-recurring] owner run failed:', err.message);
      return c.json({ error: 'Could not update recurring plans. Please try again.' }, 500);
    }
  };
}

export const recurringRunHandler = createRecurringRunHandler();
