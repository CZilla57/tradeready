# Launch readiness handoff

Written 2026-12-28, updated 2026-12-29. Covers what is still open after the launch-readiness review.
Line numbers are from commit `bb58bfa5`; search for the function name if they moved.

## Where things stand

- Live on the App Store: 2.0.0 (build 16), since 2026-11-21.
- Next release: 2.0.1 (build 18). Not uploaded as of this writing. The owner uploads it.
- TestFlight: 2.0.1 (build 17) was uploaded on 2026-12-29 with Sentry and PostHog on. Use it for
  the phone checks, not for submission: it predates `79059c24`, which corrects where the app says
  Moonshot (Kimi) stores data.
- Privacy policy: corrected and published on 2026-12-29 (`0488aca` in the `tradeready-legal` repo).
  It covers PostHog, Sentry, job photos and all seven AI providers. It promises to delete a user's
  PostHog data if they email to ask; that is done by hand in PostHog.
- Code: local branch `fix/launch-readiness`. Pushed to GitHub on 2026-12-29, not merged. It is
  about 90 commits ahead of `origin/master`.
- Server: the live Worker (`26fccb5c-4da8-4ecc-8633-c983b6356d49`) was deployed from
  `f1c962e3` on 2026-12-29 at 15:18 UTC. The version before it was
  `67970d5e-c6fb-4175-b5b1-26ae72eabcdc`.
- Database: `20260920`, `20260921`, `20260922` and `20261228` were applied on 2026-12-28
  (reported by the session that applied them). `20261229` and `20261230` were
  applied and checked on 2026-12-29. Every table, function and trigger from the migrations up to
  `20261003` exists live (checked by name only).
- Pay page with tips: published (`1b29833` in the `tradeready-legal` repo).
- Uncommitted owner changes, not part of this work. Leave them alone:
  `docs/app-store-listing.md`, `docs/native-ios-migration-roadmap.md`,
  `docs/post-launch-feature-roadmap.md`, `native/TradeReadyNative/Components.swift`,
  `generated_images/`, `native/TradeReadyNative.xcodeproj/xcshareddata/`.

Already fixed, do not redo: saved emergency/travel/tax pricing, mileage and 2027 tax
figures, the January tax card, declining a booking, the estimate PDF attachment, coach
recovery, Siri phrases, deposits replacing the bill, and reschedules reaching customers.

## Fixed on 2026-12-29 (server live, app not released)

These changes are committed on `fix/launch-readiness` and pushed. The server changes are live. The
app changes need the 2.0.1 build before customers see them.

**Status:** both migrations were applied to the live database and checked on 2026-12-29. Every
object listed in `supabase/verify/missing_objects.sql` was there too. The Worker was deployed after
them. The first scheduled run on it
finished without errors and updated the one active job plan; no visit was due inside 60 days. Next:
release the app.

**The order used**, for reference: both migrations, then the Worker, then the app.

1. `supabase/migrations/20261229_autopay_occurrence_email_retry.sql`. Without it the new Worker
   stops autopay, invoice emails and reminders.
2. `supabase/migrations/20261230_recurring_records.sql`. Without it the new Worker creates no
   recurring visits or invoices and logs an error every 15 minutes; everything else works.

The checks are read-only; no rows means the migration is in place: `supabase/verify/autopay_occurrence_email_retry.sql` and
`supabase/verify/recurring_records.sql`.

1. **Autopay charging twice for one period.** Reproduced in a test, then fixed.
   - The database now allows one charge per customer, plan, period and attempt, whatever the
     invoice ID.
   - The refund suspicion was half right. A refunded autopay charge was already safe. A payment
     made on the pay page, then refunded and voided, was charged again to the saved card. Neither
     is charged now.
   - Plan invoices get the same ID on every device (`NativeRecurringInvoices.invoiceID`), so two
     devices make one invoice. A device that was offline only adds its copy if the cloud has none,
     so it cannot undo a payment, an edit or a deletion.
   - A device still on 2.0.0 uses the old IDs. It can still create a duplicate invoice, but
     autopay will charge only one of them. The old React Native app cannot read the issue date
     from the new IDs.
2. **Failed automatic emails.** A failed invoice email or reminder is retried after about
   15 minutes, 1 hour, 4 hours and 12 hours (`backend-workers/lib/emailRetry.js`). After five
   attempts the owner gets an alert. An email that may already have gone out is only resent with
   the same Resend key, within the 24 hours Resend remembers it, so the customer gets one copy.
   Emails that failed before this change are not resent.
3. **One incomplete record blocking the app.** The app loads everything it can read and lists the
   rest in a notice and in Settings › Cloud Sync. It never writes over or deletes a record it could
   not read: a change to an older copy waits in Cloud Sync with Retry and Discard.
   - Still blocks the app: business settings that cannot be read, or a record that belongs to
     another account (on purpose).
   - Known limit: an edit already waiting on a device when a record turns unreadable is still sent,
     because the app sends its changes before it reads new ones.
   - Known limit: an unreadable invoice's number is not known, so a new invoice could reuse it.
4. **Smaller fixes.**
   - Both upload scripts default to 2.0.1 and build 17 (enter 18 for the next upload), and pass the
     PostHog key (and the host, if set).
     The upload wizard asks for the key. Check App Privacy in App Store Connect before turning
     analytics on.
   - A portal request now reaches the owner as "Reschedule requested", "Cancellation requested" or
     "New work request", with the job named.
   - The route map shows numbered pins and the roads between them.
   - Bookable times read every job and every held slot, not just the first page.
   - The confusing sentence on the booking and customer portal link screens is reworded.

5. **Recurring jobs and invoices no longer wait for the app to be opened.** The owner chose: the
   server creates them, visits appear 60 days ahead, and pausing or cancelling removes upcoming
   visits the owner hasn't changed.
   - The Worker does this every 15 minutes, before autopay and invoice emails
     (`backend-workers/lib/recurring/`). The app also asks for it right after a plan syncs
     (`POST /api/recurring/run`), so changes show quickly.
   - A visit stays if the owner changed or moved it, or if it has a photo, form, invoice, expense or
     trip. Today's and past visits always stay. A visit the owner deleted is never made again.
   - Resuming puts the visits back. Dates that passed while paused are skipped, and don't use up a
     "number of jobs" limit.
   - Changing how often a plan repeats moves the unchanged visits to the new dates.
   - Plan invoices are created on their date, not ahead, with a payment link when Stripe is
     connected. As before, only the newest is emailed when several are overdue.
   - The app and server give a visit or invoice the same ID, so there is only ever one. The app still
     creates what is due if the server hasn't. Both check the same examples
     (`native/RecurringJobTests/Fixtures/recurring-vectors.json`); change the two together.
   - The recurring jobs screen has a new "Cancel series" button, and Pause explains what it removes.
   - Known limit: the owner's time zone is only known if they saved booking hours. Otherwise the
     server uses Hawaii time, so a plan invoice can appear a few hours into the day.
   - Known limit: an automatic invoice email waits up to 24 hours for the app to make the PDF, then
     goes out without one.
   - Known limit: an invoice made by hand on an offline phone can get the same number as one the
     server made meanwhile.
   - Reminders to confirm tomorrow's job cover a series' nearest 20 visits, because the app may only
     have 60 notifications waiting.
   - Money's revenue forecast counts every scheduled job, so it now includes 60 days of visits.

## Fix next

Nothing from the review is left to build. The open items are the decisions and tasks below.

## Owner decisions

- Estimates: should sales tax have its own line? Customers currently see emergency, travel and tax
  combined as "Overhead & operating costs" (`native/TradeReadyNative/Domain/JobInvoiceDomain.swift`,
  also `utils/invoiceHelpers.ts` and `web/src/ui/billableMath.ts`).
- `CLAUDE.md` says there are no current app users. The app is live, so that rule needs review.

## Owner tasks

- Before submitting: update App Privacy in App Store Connect. Analytics is on in build 17, and the
  public page is missing Payment Info. Details are in the 2.0.1 checklist in
  `docs/app-store-listing.md`.
- Upload 2.0.1 (build 18): run `scripts/testflight-upload-wizard.sh` and type 18 for the build number;
  it still suggests 17. It builds whatever is in the folder, uncommitted edits included.
  Paste the Sentry DSN when asked, or crash reporting will be off.
- Check on a phone, with 2.0.1 from TestFlight (build 17 is there now):
  - [ ] Email an estimate; the PDF is attached.
  - [ ] Hold a long AI coach chat, and scan a receipt.
  - [ ] Say a Siri phrase.
  - [ ] Connect Stripe and take a real payment with a tip.
  - [ ] Approve a test estimate; the owner gets a notice.
  - [ ] Decline a booking, and reschedule another; the customer gets both emails.
  - [ ] Turn the booking link off and on.
  - [ ] Set up a weekly repeat; visits for 60 days appear within a minute. Pause it; they go. Resume
        it; they come back.

## What was tested

The 2026-12-29 changes:

- All 148 native suites pass. A late change to job reminders was followed by a rerun of the 28
  suites that include it. The Release build succeeds. Worker tests (779) and Jest (3,529) pass. The
  web portal's tests were not rerun because its code did not change.
- Both migrations were applied twice to a throwaway local Postgres, and their checks found nothing
  missing. The recurring function was exercised there too
  (`supabase/verify/local/recurring_records_test.sql`).
- Live: the Worker's first scheduled run (15:30 UTC) called the recurring function and updated a real
  plan. Nothing was due, so it created no visits or invoices.
- `79059c24` (Moonshot text): the two suites that cover it pass and the Release build succeeds.
- Not tested: the new notice, the route map and the recurring jobs prompts on a screen, creating a
  visit or invoice on the live project, a real autopay charge, or a real failed email.

Before that:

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
