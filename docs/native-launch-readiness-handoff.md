# Launch readiness handoff

Written 2026-12-28. Covers what is still open after the launch-readiness review.
Line numbers are from commit `bb58bfa5`; search for the function name if they moved.

## Where things stand

- Live on the App Store: 2.0.0 (build 16), since 2026-11-21.
- Next release: 2.0.1 (build 17). Not uploaded as of this writing. The owner uploads it.
- Code: local branch `fix/launch-readiness`, `bb58bfa5`. Not pushed, not merged. It is
  87 commits ahead of `origin/master`, so this Mac holds the only copy of that work.
- Server: the live Worker (`67970d5e-c6fb-4175-b5b1-26ae72eabcdc`) was deployed from
  `c7b14d5b`. Nothing in `backend-workers/` or `supabase/` changed in `bb58bfa5`.
- Database: `20260920`, `20260921`, `20260922` and `20261228` were applied on 2026-12-28
  (reported by the session that applied them). The other migrations have not been
  confirmed live; see "Owner tasks".
- Pay page with tips: published (`1b29833` in the `tradeready-legal` repo).
- Uncommitted owner changes, not part of this work. Leave them alone:
  `docs/app-store-listing.md`, `docs/native-ios-migration-roadmap.md`,
  `docs/post-launch-feature-roadmap.md`, `native/TradeReadyNative/Components.swift`,
  `generated_images/`, `native/TradeReadyNative.xcodeproj/xcshareddata/`.

Already fixed, do not redo: saved emergency/travel/tax pricing, mileage and 2027 tax
figures, the January tax card, declining a booking, the estimate PDF attachment, coach
recovery, Siri phrases, deposits replacing the bill, and reschedules reaching customers.

## Fix next

Ordered by risk. "Confirmed" means the cause was read in the current code. None of these
has been reproduced live.

### 1. Autopay could charge a customer twice for one period (confirmed, part suspected)

- Cause: each device gives a generated recurring invoice its own new ID (`makeInvoiceID()`,
  `native/TradeReadyNative/Domain/NativeRecurringInvoices.swift:99`). The duplicate check on
  `(recurringInvoiceId, occurrenceNumber)` only sees invoices already on that device.
- The server claims charges by invoice ID and does not compare occurrence numbers
  (`backend-workers/lib/autopay/selectInvoicesToCharge.js`, `backend-workers/lib/autopay/store.js:216`).
- Result: two devices that both generate the same period before syncing make two invoices,
  and both can be charged.
- Fix: make the server allow one charge per user, plan and occurrence. Deriving the invoice ID
  from the plan and occurrence would also stop the duplicate invoice.
- Suspected only: a payment refunded in Stripe and voided in the app within the 7-day charge
  window might be charged again. The claim check may already prevent this. Write the test first.

### 2. Failed automatic emails are never retried (confirmed)

- Files: `backend-workers/lib/sendInvoiceEmails.js`, `backend-workers/lib/sendReminders.js`.
- Cause: the log row is inserted before sending. If the send fails, the row is marked `failed`,
  and any existing row blocks that invoice from then on.
- Result: one email outage means the customer never gets the invoice or reminder, and the owner
  is not told.
- Fix: retry `failed` rows a limited number of times, then tell the owner. A row stuck at
  `pending` may have been sent, so do not resend it blindly. Resend's idempotency keys may
  help; check its docs. Needs a Worker deploy.

### 3. One incomplete cloud record blocks the whole app (reproduced on a local stand-in server)

- File: `native/TradeReadyNative/NativeInitialSync.swift:273`.
- A job without `notes` stopped the app at "Cloud data unavailable" (`canonical-apply/jobs`).
  It recovered once the record was repaired. A user could not repair it themselves.
- The web portal writes every required job field and the Worker writes no jobs, so no way to
  cause this for jobs is known. Other record types were not checked.
- Decide first: skipping a bad record must not let the app overwrite or delete it. A safe shape is
  to set it aside, load the rest, and show a notice.

### 4. Recurring jobs and invoices appear only when the app is opened (confirmed)

- Files: `native/TradeReadyNative/Domain/NativeRecurringJobs.swift:63`, and
  `runRecurringJobGeneration` and `refreshRecurringInvoices` in `native/TradeReadyNative/AppStore.swift`.
- Results: a visit due next week is not on the calendar yet. Invoices created more than 7 days
  after their due date are not charged by autopay.
- This is a larger project: either generate ahead of time in the app, or move generation to the
  server. Do item 1 first, because server generation adds another source of duplicates.

### 5. Smaller fixes

- Upload script: `scripts/testflight-upload-wizard.sh:233` still defaults to 2.0.0 and build 16.
- Analytics: the upload scripts never pass the PostHog key or host, so analytics is off in every
  scripted build. `native/Info.plist` expects `TRADEREADY_POSTHOG_API_KEY` and
  `TRADEREADY_POSTHOG_HOST`.
- Portal follow-ups: a customer's change request from the portal is emailed to the owner as
  "New quote request" (`backend-workers/lib/estimate/portalRequest.js:109` calls `notifyOwner` in
  `backend-workers/lib/booking/notifyOwner.js`).
- Route map: it never shows pins or lines, because `previewCoordinate` in
  `native/TradeReadyNative/NativeRouteView.swift` always returns nil.
- Bookable times: `fetchJobsData` in `backend-workers/lib/booking/store.js` reads one page of jobs.
  If the database caps results (often 1,000), a busy owner could be double-booked. Use `sbGetAll`
  from `backend-workers/lib/autopay/store.js`.
- Booking link screen: "Nothing here claims a published state" is hard to follow. Reword it.

## Owner decisions

- Estimates: should sales tax have its own line? Customers currently see emergency, travel and tax
  combined as "Overhead & operating costs" (`native/TradeReadyNative/Domain/JobInvoiceDomain.swift`,
  also `utils/invoiceHelpers.ts` and `web/src/ui/billableMath.ts`).
- App Store listing: it promises "cash-flow forecasts", but the review found a revenue forecast.
  Reword the listing or build it.
- `CLAUDE.md` says there are no current app users. The app is live, so that rule needs review.

## Owner tasks

- Upload 2.0.1: run the upload script and type version `2.0.1` and build `17`. Do not press Enter
  for the defaults. Paste the Sentry DSN when asked, or crash reporting will be off.
- Database: run `supabase/verify/missing_objects.sql` in the Supabase SQL editor. It only reads.
  No rows means nothing is missing.
- Back up the code by pushing `fix/launch-readiness` to GitHub.
- Check on a phone, with 2.0.1 from TestFlight:
  - [ ] Email an estimate; the PDF is attached.
  - [ ] Hold a long AI coach chat, and scan a receipt.
  - [ ] Say a Siri phrase.
  - [ ] Connect Stripe and take a real payment with a tip.
  - [ ] Approve a test estimate; the owner gets a notice.
  - [ ] Decline a booking, and reschedule another; the customer gets both emails.
  - [ ] Turn the booking link off and on.

## What was tested

- `bb58bfa5`: all 150 native suites pass (two needed a rerun), the Release build succeeds, and the
  web portal's screen and UI tests pass (193).
- Worker tests (727) pass; the server code has not changed since. Jest passed (3,524).
- Simulator, with sample data and a local stand-in server: sign-up, estimate, deposit, scheduling,
  invoice, final payment, declining a booking, and the money and settings screens.
- Not tested live: real payments, emails, AI calls, Siri, and anything on a phone. The coach fixes
  were tested in code only.

## Working notes

- Do not edit Swift files while the native suites run. They fail with "modified during the build".
- After changing a test file, run `node scripts/parity-manifest.mjs --write`.
- Root Jest: add `--testPathIgnorePatterns '/node_modules/' '/\.claude/' '<rootDir>/web/'`, or it
  also runs copies in other worktrees.
- Web tests use Vitest and need `NODE_OPTIONS=--no-experimental-webstorage` on Node 26.
- Commits, pushes, deploys, uploads and live database changes each need the owner's yes.
