// Owner notice for a customer's online Approve / Decline of an estimate or a
// change order. The customer's page says "Your tradesperson has been
// notified", so the owner gets an email (and a push when a token exists)
// through the shared owner-alert sender.
//
// Fire-and-forget by contract: a lost notice never fails or delays the
// customer's decision. Callers send it once, after the write that recorded
// the decision landed, never for a replay of an already approved document.
// The text carries no link token, signature data, IP or email address.

const { alertOwner } = require('../ownerAlert.js');
const { fetchSettingsData } = require('./portalRequestStore.js');

function clean(value, max) {
  return String(value == null ? '' : value).replace(/\s+/g, ' ').trim().slice(0, max);
}

function money(value) {
  const n = typeof value === 'number' ? value : NaN;
  if (!Number.isFinite(n)) return '';
  return n.toLocaleString('en-US', { style: 'currency', currency: 'USD', minimumFractionDigits: 2, maximumFractionDigits: 2 });
}

// Pure. `documentType` is 'estimate' or 'change_order'; `selection` is the
// choice the Worker resolved (good/better/best), or null.
function buildDecisionAlert({ documentType, decision, job, changeOrder, signerName, declineReason, selection }) {
  const data = job || {};
  const isChange = documentType === 'change_order';
  const approved = decision === 'approved';
  const noun = isChange ? 'Change order' : 'Estimate';
  const verb = approved ? 'approved' : 'declined';
  const title = clean(data.title, 120) || 'Untitled job';
  const customer = clean(data.customerName, 80) || 'Your customer';
  const signer = clean(signerName, 80);
  const reason = clean(declineReason, 500);
  const chosen = approved && selection ? clean(selection.tierName, 80) : '';
  const total = approved && selection ? money(selection.total) : '';

  const lines = [
    `${customer} ${verb} the ${isChange ? 'change order' : 'estimate'} for "${title}".`,
    '',
  ];
  const changeTitle = isChange ? clean(changeOrder && (changeOrder.title || changeOrder.description), 120) : '';
  if (changeTitle) lines.push(`Change: ${changeTitle}`);
  if (chosen) lines.push(`Option chosen: ${chosen}`);
  if (total) lines.push(`Approved total: ${total}`);
  if (approved && signer) lines.push(`Approved by: ${signer}`);
  if (!approved && reason) lines.push(`Reason given: ${reason}`);
  if (lines[lines.length - 1] !== '') lines.push('');
  lines.push(approved
    ? 'Open TradeReady to see the approval on the job.'
    : 'Open TradeReady to follow up or send a new version.');

  return {
    subject: `${noun} ${verb}: ${customer}, ${title}`.slice(0, 120),
    text: lines.join('\n'),
    pushTitle: `${noun} ${verb}`,
    pushBody: `${customer}: ${title}`,
  };
}

// Never throws.
async function notifyOwnerOfDecision(env, { userId, jobId, ...details }) {
  try {
    const settings = await fetchSettingsData(env, userId).catch(() => ({}));
    await alertOwner(env, {
      userId,
      settings,
      alert: buildDecisionAlert(details),
      data: { type: 'estimate_decision', jobId: String(jobId) },
    });
  } catch (err) {
    console.error('[estimate/decision-notice] failed:', err.message);
  }
}

module.exports = { buildDecisionAlert, notifyOwnerOfDecision };
