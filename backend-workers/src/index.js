// TradeReady backend on Cloudflare Workers — Hono app mirroring the Vercel
// backend's public URL surface exactly (same paths, same responses).
//
// Routing notes, all deliberate:
// - app.all + in-handler method checks (not app.post/app.get): on Vercel every
//   method reached the handler and wrong methods got the handler's own
//   405 {error} WITH its CORS headers. Method-scoped Hono routes would turn
//   those into bare 404s — a behavior change.
// - The Vercel [action].js dispatchers (booking, estimate) become real routes;
//   the per-prefix catch-alls below reproduce their 404 {error:'Not found'}
//   for unknown actions.
// - The four stripe/connect routes were vercel.json rewrites onto
//   api/stripe/connect.js?action=…; here they are plain routes (the rewrite
//   layer isn't a Workers concept). The internal /api/stripe/connect?action=…
//   URL was never called by the app and is not reproduced.
// - No global middleware. Each route owns its CORS/auth/rate-limit exactly
//   like the source files did, and the Stripe webhook (Phase 2) must read its
//   own raw body — nothing here may touch a request body before the handler.

import { Hono } from 'hono';
import { runReminders } from '../lib/sendReminders.js';
import { runQuarterHourly } from '../lib/cronQuarterHourly.js';
import { pruneApiLogs } from '../lib/api/retention.js';

import { aiChatHandler } from './routes/aiChat.js';
import { pricebookSuggestHandler } from './routes/pricebookSuggest.js';
import { receiptExtractHandler } from './routes/receiptExtract.js';
import { deleteAccountHandler } from './routes/deleteAccount.js';
import { createPaymentLinkHandler } from './routes/createPaymentLink.js';
import { invoicePdfHandler } from './routes/invoicePdf.js';
import { photosHandler } from './routes/photos.js';
import { photosPublicHandler } from './routes/photosPublic.js';
import { subscriptionWebhookHandler } from './routes/subscriptionWebhook.js';
import { bookingMintHandler } from './routes/booking/mint.js';
import { bookingAdminHandler } from './routes/booking/admin.js';
import { bookingConfigHandler } from './routes/booking/config.js';
import { bookingSubmitHandler } from './routes/booking/submit.js';
import { bookingSlotsHandler } from './routes/booking/slots.js';
import { bookingReserveHandler } from './routes/booking/reserve.js';
import { bookingManageHandler } from './routes/booking/manage.js';
import { bookingRespondHandler } from './routes/booking/respond.js';
import { estimateCreateLinkHandler } from './routes/estimate/createLink.js';
import { estimateReviseDeclinedHandler } from './routes/estimate/reviseDeclined.js';
import { estimateRespondHandler } from './routes/estimate/respond.js';
import { estimateViewHandler } from './routes/estimate/view.js';
import { estimateRequestUpdateHandler } from './routes/estimate/requestUpdate.js';
import { portalViewHandler } from './routes/estimate/portalView.js';
import { portalIcsHandler } from './routes/estimate/portalIcs.js';
import { portalRequestHandler } from './routes/estimate/portalRequest.js';
import { portalManageHandler } from './routes/estimate/portalManage.js';
import { changeViewHandler } from './routes/estimate/changeView.js';
import { changeRespondHandler } from './routes/estimate/changeRespond.js';
import { calendarBusyHandler } from './routes/calendar/busy.js';
import { esignCopyHandler } from './routes/esign/copy.js';
import { esignPreviewHandler } from './routes/esign/preview.js';
import { esignVerifyHandler } from './routes/esign/verify.js';
import { esignPublicKeysHandler } from './routes/esign/publicKeys.js';
import { esignRecordHandler } from './routes/esign/record.js';
import { connectStatusHandler } from './routes/stripe/connectStatus.js';
import { createConnectAccountHandler } from './routes/stripe/createConnectAccount.js';
import { disconnectHandler } from './routes/stripe/disconnect.js';
import { connectReturnHandler } from './routes/stripe/connectReturn.js';
import { stripeWebhookHandler } from './routes/stripe/webhook.js';
import { cronSendRemindersHandler, cronSendInvoiceEmailsHandler, cronRunAutopayHandler, cronRunRecurringHandler } from './routes/cron.js';
import { recurringRunHandler } from './routes/recurring/run.js';
import { payViewHandler } from './routes/pay/view.js';
import { payCheckoutHandler } from './routes/pay/checkout.js';
import { payAutopayOffHandler } from './routes/pay/autopayOff.js';
import { autopayStatusHandler } from './routes/autopay/status.js';
import { autopayManageHandler } from './routes/autopay/manage.js';
import { connectionTokenHandler, locationHandler, paymentIntentHandler } from './routes/terminal.js';
import { apiV1Handler } from './routes/api/v1.js';
import { apiKeysManageHandler } from './routes/api/keysManage.js';

const app = new Hono();

app.all('/api/ai-chat', aiChatHandler);
app.all('/api/pricebook-suggest', pricebookSuggestHandler);
app.all('/api/receipt-extract', receiptExtractHandler);
app.all('/api/delete-account', deleteAccountHandler);
app.all('/api/create-payment-link', createPaymentLinkHandler);
app.all('/api/invoice-pdf', invoicePdfHandler);
app.all('/api/photos/:photoId', photosHandler);
app.all('/api/photos-public/:photoId', photosPublicHandler);
app.all('/api/subscription/webhook', subscriptionWebhookHandler);

app.all('/api/booking/mint', bookingMintHandler);
app.all('/api/booking/admin', bookingAdminHandler);
app.all('/api/booking/config', bookingConfigHandler);
app.all('/api/booking/submit', bookingSubmitHandler);
app.all('/api/booking/slots', bookingSlotsHandler);
app.all('/api/booking/reserve', bookingReserveHandler);
app.all('/api/booking/manage', bookingManageHandler);
app.all('/api/booking/respond', bookingRespondHandler);
app.all('/api/booking/:action', (c) => c.json({ error: 'Not found' }, 404));

app.all('/api/estimate/create-link', estimateCreateLinkHandler);
app.all('/api/estimate/revise-declined', estimateReviseDeclinedHandler);
app.all('/api/estimate/respond', estimateRespondHandler);
app.all('/api/estimate/view', estimateViewHandler);
app.all('/api/estimate/request-update', estimateRequestUpdateHandler);
app.all('/api/estimate/portal-view', portalViewHandler);
app.all('/api/estimate/portal-ics', portalIcsHandler);
app.all('/api/estimate/portal-request', portalRequestHandler);
app.all('/api/estimate/portal-manage', portalManageHandler);
app.all('/api/estimate/change-view', changeViewHandler);
app.all('/api/estimate/change-respond', changeRespondHandler);
app.all('/api/estimate/:action', (c) => c.json({ error: 'Not found' }, 404));

// Phase 26: the owner's calendar busy times (on-device EventKit path).
app.all('/api/calendar/busy', calendarBusyHandler);
app.all('/api/calendar/:action', (c) => c.json({ error: 'Not found' }, 404));
// Phase 19 e-signatures: signer copy, unsigned preview, public verification,
// published keys, and the owner app's record fetch.
app.all('/api/esign/copy', esignCopyHandler);
app.all('/api/esign/preview', esignPreviewHandler);
app.all('/api/esign/verify', esignVerifyHandler);
app.all('/api/esign/public-keys', esignPublicKeysHandler);
app.all('/api/esign/record', esignRecordHandler);
app.all('/api/esign/:action', (c) => c.json({ error: 'Not found' }, 404));

app.all('/api/stripe/connect-status', connectStatusHandler);
app.all('/api/stripe/create-connect-account', createConnectAccountHandler);
app.all('/api/stripe/disconnect', disconnectHandler);
app.all('/api/stripe/connect-return', connectReturnHandler);
// Reads its own raw body via c.req.text() — keep this app middleware-free so
// nothing consumes the body before signature verification (see file header).
app.all('/api/stripe/webhook', stripeWebhookHandler);

// Phase 24 pay page (browser-facing, applyCors, signed tokens) and the
// owner's autopay routes (JWT, appCors).
app.all('/api/pay/view', payViewHandler);
app.all('/api/pay/checkout', payCheckoutHandler);
app.all('/api/pay/autopay-off', payAutopayOffHandler);
app.all('/api/pay/:action', (c) => c.json({ error: 'Not found' }, 404));
app.all('/api/autopay/status', autopayStatusHandler);
app.all('/api/autopay/manage', autopayManageHandler);
app.all('/api/autopay/:action', (c) => c.json({ error: 'Not found' }, 404));

// Phase 18 Tap to Pay owner routes (JWT, appCors, per-user limits).
app.all('/api/terminal/connection-token', connectionTokenHandler);
app.all('/api/terminal/location', locationHandler);
app.all('/api/terminal/payment-intent', paymentIntentHandler);
app.all('/api/terminal/:action', (c) => c.json({ error: 'Not found' }, 404));

// The owner's recurring visits and plan invoices, right after a plan changes.
app.all('/api/recurring/run', recurringRunHandler);

// Manual-run fallback; the production trigger is scheduled() below.
app.all('/api/cron/send-reminders', cronSendRemindersHandler);
app.all('/api/cron/send-invoice-emails', cronSendInvoiceEmailsHandler);
app.all('/api/cron/run-autopay', cronRunAutopayHandler);
app.all('/api/cron/run-recurring', cronRunRecurringHandler);

// Phase 23 read-only open API. One handler owns every /v1 path (routing,
// GET-only, key auth, scopes, limits and its own JSON 404) — see
// src/routes/api/v1.js. No CORS on purpose: keys are server-to-server only.
app.all('/v1', apiV1Handler);
app.all('/v1/*', apiV1Handler);
// Owner key management for Settings → API access (JWT + appCors).
app.all('/api/api-keys/manage', apiKeysManageHandler);

// Anything else under this Worker: JSON 404 (Vercel served its own 404 page).
app.notFound((c) => c.json({ error: 'Not found' }, 404));

export default {
  fetch: app.fetch,
  // Workers Cron Triggers (wrangler.toml [triggers]) dispatched by pattern:
  // */15 → the invoice auto-email sweep; the daily 15:00 UTC trigger keeps
  // running the payment reminders. At 15:00 both fire — disjoint batches
  // over different log tables, harmless. Only Cloudflare's scheduler can
  // invoke this, so the CRON_SECRET bearer check lives solely on the manual
  // HTTP fallback routes.
  //
  // The */15 tick creates recurring visits and plan invoices first.
  // Phase 24: then it runs the autopay sweep, then the invoice
  // emails with its hand-off (autopayHandled → 'superseded' instead of a
  // second email; autopayByInvoice → the "charged automatically" line), in
  // one waitUntil. An autopay failure never blocks the invoice emails.
  async scheduled(event, env, ctx) {
    if (event.cron === '*/15 * * * *') {
      ctx.waitUntil(runQuarterHourly(env));
      return;
    }
    ctx.waitUntil(
      runReminders(env).catch((err) =>
        console.error('[send-reminders] scheduled run failed:', err.message)
      )
    );
    // Phase 23 retention: access log 90 days, usage counters 2 days.
    ctx.waitUntil(
      pruneApiLogs(env).catch((err) =>
        console.error('[api-retention] scheduled run failed:', err.message)
      )
    );
  },
};
