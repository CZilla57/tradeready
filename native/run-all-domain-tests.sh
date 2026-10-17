#!/bin/sh
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

# Registration guard (Phase 10 final review I3): every native/run-*-tests.sh runner
# must be invoked below, or this aggregate fails before running anything. The
# check lives in native/check-runner-registration.sh so CI can run it alone.
sh "$ROOT_DIR/native/check-runner-registration.sh"

# Parity matrix owner/test columns and the golden-fixture manifest must be
# current (regenerate with: node scripts/parity-manifest.mjs --write).
sh "$ROOT_DIR/native/run-fixture-manifest-check.sh"

"$ROOT_DIR/native/run-domain-tests.sh"
sh "$ROOT_DIR/native/run-canonical-tests.sh"
"$ROOT_DIR/native/run-snapshot-tests.sh"
"$ROOT_DIR/native/run-repository-tests.sh"
"$ROOT_DIR/native/run-money-card-tests.sh"
"$ROOT_DIR/native/run-expense-editor-tests.sh"
"$ROOT_DIR/native/run-mileage-log-tests.sh"
"$ROOT_DIR/native/run-pricebook-ui-tests.sh"
"$ROOT_DIR/native/run-export-import-ui-tests.sh"
"$ROOT_DIR/native/run-phase9-qualification-tests.sh"
"$ROOT_DIR/native/run-legacy-import-tests.sh"
"$ROOT_DIR/native/run-migration-coordinator-tests.sh"
# Phase 12 (task 13, 12.01, SC4): the legacy migration path is never removed or unwired.
sh "$ROOT_DIR/native/run-legacy-migration-retention-tests.sh"
"$ROOT_DIR/native/run-auxiliary-activation-tests.sh"
"$ROOT_DIR/native/run-authenticated-identity-tests.sh"
"$ROOT_DIR/native/run-build-environment-tests.sh"
"$ROOT_DIR/native/run-supabase-auth-tests.sh"
"$ROOT_DIR/native/run-initial-sync-tests.sh"
"$ROOT_DIR/native/run-delta-sync-tests.sh"
"$ROOT_DIR/native/run-mutation-queue-tests.sh"
sh "$ROOT_DIR/native/run-record-deletion-tests.sh"
"$ROOT_DIR/native/run-mutation-push-tests.sh"
"$ROOT_DIR/native/run-sync-coordinator-tests.sh"
sh "$ROOT_DIR/native/run-background-refresh-tests.sh"
sh "$ROOT_DIR/native/run-job-photo-transfer-tests.sh"
"$ROOT_DIR/native/run-two-device-convergence-tests.sh"
"$ROOT_DIR/native/run-sync-backfill-tests.sh"
"$ROOT_DIR/native/run-subscription-tests.sh"
"$ROOT_DIR/native/run-account-deletion-tests.sh"
"$ROOT_DIR/native/run-typed-account-state-tests.sh"
"$ROOT_DIR/native/run-app-group-pending-open-url-tests.sh"
"$ROOT_DIR/native/run-widget-snapshot-tests.sh"
sh "$ROOT_DIR/native/run-app-intent-queue-tests.sh"
  "$ROOT_DIR/native/run-appointment-messaging-tests.sh"
  "$ROOT_DIR/native/run-appointment-notification-tests.sh"
sh "$ROOT_DIR/native/run-estimate-approval-link-tests.sh"
# Phase 25: good/better/best quote options (shared selection vectors with the Worker).
sh "$ROOT_DIR/native/run-quote-options-tests.sh"
sh "$ROOT_DIR/native/run-quote-options-store-tests.sh"
# Phase 20: custom job / inspection forms (pure domain; store wiring is in store-integration).
sh "$ROOT_DIR/native/run-job-forms-tests.sh"
# Phase 33: customer tags + opt-out, and past-customer campaigns (pure domain;
# store wiring is in store-integration).
sh "$ROOT_DIR/native/run-customer-tags-tests.sh"
sh "$ROOT_DIR/native/run-campaign-tests.sh"
# Phase 27: lead source tracking (normalizer, capture rules, report, coach block).
sh "$ROOT_DIR/native/run-lead-source-tests.sh"
# Phase 23: Settings > API access (key-management transport, view model, source guards).
sh "$ROOT_DIR/native/run-api-access-tests.sh"
# Phase 32: quote expiration dates (pure policy + shared expiry vectors with the Worker).
sh "$ROOT_DIR/native/run-quote-expiry-tests.sh"
sh "$ROOT_DIR/native/run-quote-expiry-store-tests.sh"
# Phase 21: multi-property and equipment history (properties, merge, warranty insight).
sh "$ROOT_DIR/native/run-properties-equipment-tests.sh"
# Phase 34: referral program (codes with the Worker's shared vectors, intake
# decision, credits, report control total, coach block, Today insight).
sh "$ROOT_DIR/native/run-referral-tests.sh"
# Phase 24: card on file + autopay (pure status policy + owner-route transport).
sh "$ROOT_DIR/native/run-autopay-tests.sh"
# Phase 28: tips on online payments (ledger, cash basis, Money card, CSV/package rows, Settings toggle).
sh "$ROOT_DIR/native/run-tips-tests.sh"
# Phase 19: e-signatures with audit trail (snapshot additions, signed record, settings).
sh "$ROOT_DIR/native/run-esign-tests.sh"
sh "$ROOT_DIR/native/run-estimate-pdf-tests.sh"
sh "$ROOT_DIR/native/run-estimate-delivery-tests.sh"
sh "$ROOT_DIR/native/run-estimate-message-draft-tests.sh"
sh "$ROOT_DIR/native/run-estimate-follow-up-tests.sh"
sh "$ROOT_DIR/native/run-estimate-follow-up-notification-tests.sh"
sh "$ROOT_DIR/native/run-review-request-tests.sh"
sh "$ROOT_DIR/native/run-change-order-tests.sh"
sh "$ROOT_DIR/native/run-job-profitability-tests.sh"
sh "$ROOT_DIR/native/run-change-order-approval-link-tests.sh"
sh "$ROOT_DIR/native/run-customer-contact-action-tests.sh"
"$ROOT_DIR/native/run-widget-action-replay-tests.sh"
"$ROOT_DIR/native/run-next-job-widget-tests.sh"
"$ROOT_DIR/native/run-job-timer-widget-tests.sh"
sh "$ROOT_DIR/native/run-widget-owner-gating-tests.sh"
sh "$ROOT_DIR/native/run-deep-link-routing-tests.sh"
# G1 (Phase 12 12.00b.4): native remote push token save and tap routing.
sh "$ROOT_DIR/native/run-remote-push-tests.sh"
sh "$ROOT_DIR/native/run-analytics-transport-tests.sh"
sh "$ROOT_DIR/native/run-analytics-event-tests.sh"
sh "$ROOT_DIR/native/run-error-redaction-tests.sh"
sh "$ROOT_DIR/native/run-ai-provider-key-tests.sh"
sh "$ROOT_DIR/native/run-accessibility-audit-tests.sh"
sh "$ROOT_DIR/native/run-layout-metrics-tests.sh"
sh "$ROOT_DIR/native/run-performance-metrics-tests.sh"
sh "$ROOT_DIR/native/run-poor-network-tests.sh"
# Phase 12 (12.00b.1, I2): the rejected-change store and its account boundaries.
sh "$ROOT_DIR/native/run-rejected-changes-tests.sh"
# Phase 12 (12.00b.2-F, G6-Q1): a deleted account's legacy data is never re-imported.
sh "$ROOT_DIR/native/run-legacy-reimport-tests.sh"
# Phase 12 (12.02): the privacy-safe support report and the charter's monitoring signals.
sh "$ROOT_DIR/native/run-support-diagnostics-tests.sh"
# Phase 12 (12.00b.2-H, P12-008): a failed snapshot save leaves nothing unsaved in memory.
sh "$ROOT_DIR/native/run-save-rollback-tests.sh"
# Phase 12 (12.06): the rollback-readiness check (drain before any rollback advisory).
sh "$ROOT_DIR/native/run-rollback-readiness-tests.sh"
# Phase 12 (12.00b.2-I, P12-013): unfinished booking and portal work after a relaunch.
sh "$ROOT_DIR/native/run-schedule-booking-recovery-tests.sh"
# Task 11.13: Phase 11 cross-client qualification (RN decoders, vectors, catalog).
sh "$ROOT_DIR/native/run-phase11-qualification-tests.sh"
"$ROOT_DIR/native/run-business-rules-tests.sh"
"$ROOT_DIR/native/run-recurring-job-tests.sh"
"$ROOT_DIR/native/run-adapter-tests.sh"
"$ROOT_DIR/native/run-customer-identity-tests.sh"
sh "$ROOT_DIR/native/run-address-lookup-tests.sh"
sh "$ROOT_DIR/native/run-global-search-tests.sh"
sh "$ROOT_DIR/native/run-interaction-state-tests.sh"
sh "$ROOT_DIR/native/run-job-list-tests.sh"
sh "$ROOT_DIR/native/run-invoice-list-tests.sh"
sh "$ROOT_DIR/native/run-invoice-editing-tests.sh"
sh "$ROOT_DIR/native/run-payment-link-tests.sh"
sh "$ROOT_DIR/native/run-stripe-connect-tests.sh"
sh "$ROOT_DIR/native/run-tap-to-pay-tests.sh"
sh "$ROOT_DIR/native/run-invoice-pdf-tests.sh"
sh "$ROOT_DIR/native/run-outreach-tests.sh"
sh "$ROOT_DIR/native/run-bulk-invoice-tests.sh"
sh "$ROOT_DIR/native/run-recurring-invoice-tests.sh"
sh "$ROOT_DIR/native/run-invoice-notification-tests.sh"
"$ROOT_DIR/native/run-invoice-from-job-tests.sh"
sh "$ROOT_DIR/native/run-invoice-delivery-tests.sh"
sh "$ROOT_DIR/native/run-time-tracking-tests.sh"
sh "$ROOT_DIR/native/run-confirmation-tests.sh"
"$ROOT_DIR/native/run-store-integration-tests.sh"
sh "$ROOT_DIR/native/run-today-insights-tests.sh"
sh "$ROOT_DIR/native/run-today-briefing-tests.sh"
sh "$ROOT_DIR/native/run-coach-transport-tests.sh"
sh "$ROOT_DIR/native/run-coach-prompt-tests.sh"
sh "$ROOT_DIR/native/run-coach-complexity-tests.sh"
sh "$ROOT_DIR/native/run-chat-markdown-tests.sh"
sh "$ROOT_DIR/native/run-notification-permission-tests.sh"
sh "$ROOT_DIR/native/run-phase10-qualification-tests.sh"
# Phase 10 final review I3: 10.01/10.03 suites, the notification coordinator
# (60-cap / foreign-family / cleanup) and the two AppStore-closure runners.
sh "$ROOT_DIR/native/run-business-snapshot-tests.sh"
sh "$ROOT_DIR/native/run-insight-mute-tests.sh"
sh "$ROOT_DIR/native/run-app-rating-prompt-tests.sh"
sh "$ROOT_DIR/native/run-setup-checklist-tests.sh"
sh "$ROOT_DIR/native/run-notification-coordinator-tests.sh"
sh "$ROOT_DIR/native/run-schedule-booking-settings-tests.sh"
sh "$ROOT_DIR/native/run-calendar-editor-tests.sh"
# Pre-existing runners found unregistered by the guard above (all passing
# when registered in the Phase 10 final fix wave).
sh "$ROOT_DIR/native/run-accounting-package-tests.sh"
sh "$ROOT_DIR/native/run-availability-tests.sh"
sh "$ROOT_DIR/native/run-booking-administration-tests.sh"
sh "$ROOT_DIR/native/run-booking-attention-tests.sh"
sh "$ROOT_DIR/native/run-booking-intake-tests.sh"
sh "$ROOT_DIR/native/run-booking-response-tests.sh"
sh "$ROOT_DIR/native/run-calendar-tests.sh"
# Phase 26 (calendar sync): busy rules, the wire snapshot and the mirror planner.
sh "$ROOT_DIR/native/run-calendar-sync-tests.sh"
sh "$ROOT_DIR/native/run-csv-export-tests.sh"
sh "$ROOT_DIR/native/run-csv-import-tests.sh"
sh "$ROOT_DIR/native/run-import-engine-tests.sh"
sh "$ROOT_DIR/native/run-import-history-tests.sh"
sh "$ROOT_DIR/native/run-import-mapping-tests.sh"
sh "$ROOT_DIR/native/run-job-photo-mutation-tests.sh"
sh "$ROOT_DIR/native/run-logo-media-tests.sh"
sh "$ROOT_DIR/native/run-mileage-tests.sh"
sh "$ROOT_DIR/native/run-money-report-tests.sh"
sh "$ROOT_DIR/native/run-portal-administration-tests.sh"
sh "$ROOT_DIR/native/run-pricebook-ai-tests.sh"
sh "$ROOT_DIR/native/run-pricebook-tests.sh"
sh "$ROOT_DIR/native/run-receipt-ocr-tests.sh"
sh "$ROOT_DIR/native/run-route-planning-tests.sh"
sh "$ROOT_DIR/native/run-schedule-tests.sh"
sh "$ROOT_DIR/native/run-tax-settings-tests.sh"
sh "$ROOT_DIR/native/run-trade-template-tests.sh"
sh "$ROOT_DIR/native/run-zip-archive-tests.sh"
"$ROOT_DIR/native/run-phase-3-device-preflight-tests.sh"
"$ROOT_DIR/native/run-phase-4-device-preflight-tests.sh"
# Phase 12 (task 14, stage prep): offline stage preflight and the dry-run
# TestFlight upload helper.
sh "$ROOT_DIR/native/run-phase-12-stage-preflight-tests.sh"
sh "$ROOT_DIR/native/run-phase-12-testflight-upload-tests.sh"
(cd "$ROOT_DIR/backend-workers" && npm test)
