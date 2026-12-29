import Foundation

private var failures = 0
private func expect(_ condition: @autoclosure () -> Bool, _ label: String) { if !condition() { failures += 1; print("FAIL: \(label)") } }

private func decodeRule(_ json: String) -> Canonical.RecurringInvoice {
    try! JSONDecoder().decode(Canonical.RecurringInvoice.self, from: Data(json.utf8))
}

private func rule(
    id: String = "rule1", nextDue: String = "2026-09-01", cadence: String = "monthly",
    end: String = "\"never\"", endCount: Int? = nil, autoSend: String = "true", active: Bool = true, occurrences: Int = 0
) -> Canonical.RecurringInvoice {
    let countJSON = endCount.map { ",\"endCount\":\($0)" } ?? ""
    return decodeRule("""
    {"id":"\(id)","customerId":"c1","customerName":"Acme","description":"Maintenance","amount":150,"dueDays":30,"cadence":"\(cadence)","endCondition":\(end)\(countJSON),"occurrenceCount":\(occurrences),"nextDueDate":"\(nextDue)","isActive":\(active ? "true" : "false"),"createdAt":"2026-08-01","autoSendEnabled":\(autoSend)}
    """)
}

private func run(
    rules: [Canonical.RecurringInvoice],
    invoices: [Canonical.Invoice] = [],
    today: String = "2026-09-15",
    master: Bool = true
) -> NativeRecurringInvoiceGeneration {
    NativeRecurringInvoices.generate(
        rules: rules,
        invoices: invoices,
        contactsByID: ["c1": NativeRecurringInvoiceContact(email: "amy@acme.test", phone: "555-0100")],
        contactsByName: [:],
        existingNumbers: invoices.map { Optional($0.number) },
        today: today,
        makeInvoiceID: {
            NativeRecurringInvoices.invoiceID(ownerID: "u1", ruleID: $0, occurrence: $1, date: $2)
        },
        resolveNumber: { "INV-\($0.count + 1)" },
        autoSendMasterEnabled: master,
        stampedAt: "2026-09-15T12:00:00.000Z")
}

// Catch-up: every occurrence due through today generates; numbers span the batch.
var out = run(rules: [rule(nextDue: "2026-07-01")])
expect(out.newInvoices.count == 3, "catch-up generates every elapsed occurrence")
expect(out.newInvoices.map(\.number) == ["INV-1", "INV-2", "INV-3"], "numbers span the working batch")
expect(out.newInvoices.map(\.occurrenceNumber) == [1, 2, 3], "occurrences number in order")
expect(out.newInvoices[0].due == "2026-07-31", "due is occurrence date plus net terms")
expect(out.updatedRules.first?.nextDueDate == "2026-10-01" && out.updatedRules.first?.occurrenceCount == 3,
       "rule advances past generated occurrences")
expect(out.newInvoices.allSatisfy { $0.recurringInvoiceId == "rule1" && !$0.paid }, "linkage and unpaid state")
expect(out.newInvoices.allSatisfy { $0.email == "amy@acme.test" }, "contact snapshot at generation time")
expect(out.autoSendInvoiceIDs.count == 1 && out.autoSendInvoiceIDs[0] == out.newInvoices.last?.id,
       "only the newest occurrence is stamped for auto-send")
expect(out.didChange, "generation reports change")

// Dedupe: an occurrence pulled from another device is never recreated.
let existing = out.newInvoices
let deduped = run(rules: [rule(nextDue: "2026-07-01")], invoices: existing)
expect(deduped.newInvoices.isEmpty, "present occurrences are never recreated")
expect(deduped.updatedRules.first?.nextDueDate == "2026-10-01", "rule converges past the shared occurrence")

// Paused rules generate nothing.
let paused = run(rules: [rule(active: false)])
expect(paused.newInvoices.isEmpty && paused.updatedRules.isEmpty && !paused.didChange, "paused rules generate nothing")

// End conditions deactivate.
let byCount = run(rules: [rule(end: "\"count\"", endCount: 2, occurrences: 2)])
expect(byCount.newInvoices.isEmpty && byCount.updatedRules.first?.isActive == false, "met count ends the plan")

// Auto-send gates: rule off, master off, implausible email each withdraw the stamp.
let ruleOff = run(rules: [rule(autoSend: "false")])
expect(ruleOff.autoSendInvoiceIDs.isEmpty && ruleOff.newInvoices.allSatisfy({ $0.autoEmailRequestedAt == nil }),
       "rule opt-out stamps nothing")
let masterOff = run(rules: [rule()], master: false)
expect(masterOff.autoSendInvoiceIDs.isEmpty, "master opt-out stamps nothing")

// Resume fast-forward skips elapsed paused periods without billing them.
let forwarded = RecurrenceRules.fastForwardedInvoiceDate(
    RecurrenceState(endCondition: .never, endCount: nil, endDate: nil, occurrenceCount: 2, nextDueDate: "2026-07-01"),
    cadence: .monthly, through: "2026-09-15")
expect(forwarded == "2026-10-01", "resume skips elapsed periods")

// Local-frame date math and the email gate.
expect(NativeRecurringInvoices.addDays("2026-01-31", days: 30) == "2026-03-02", "due math stays in the local frame")
expect(NativeRecurringInvoices.isPlausibleEmail("amy@acme.test"), "plausible email passes")
expect(!NativeRecurringInvoices.isPlausibleEmail("amy@acme"), "dotless domain fails")
expect(!NativeRecurringInvoices.isPlausibleEmail("a,b@acme.test"), "list separators fail")
expect(!NativeRecurringInvoices.isPlausibleEmail(nil), "missing email fails")

// 7.16, fixed: two devices that generate the same occurrence while offline
// give its invoice the same id, so sync ends with one invoice, not two that
// could each be charged.
do {
    let shared = rule(nextDue: "2026-08-01")
    let deviceA = run(rules: [shared])
    let deviceB = run(rules: [shared])
    expect(deviceA.newInvoices.count == 2 && deviceA.newInvoices.map(\.id) == deviceB.newInvoices.map(\.id),
           "two offline devices name the same occurrence's invoice the same")
    let sequential = run(rules: [shared], invoices: deviceA.newInvoices)
    expect(sequential.newInvoices.isEmpty, "generate-after-pull converges")

    func id(owner: String = "u1", rule: String = "rule1", occurrence: Int = 1, date: String = "2026-09-01") -> String {
        NativeRecurringInvoices.invoiceID(ownerID: owner, ruleID: rule, occurrence: occurrence, date: date)
    }
    // Pinned: a change of shape would split devices on two app versions.
    expect(id() == "inv1788264000000_eda565eb903be180", "the id's shape is fixed: \(id())")
    // The same vector as backend-workers/tests/recurring.test.cjs.
    let vectorsURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("RecurringJobTests/Fixtures/recurring-vectors.json")
    let vectors = (try? JSONSerialization.jsonObject(with: Data(contentsOf: vectorsURL))) as? [String: Any]
    let idVectors = vectors?["invoiceIDs"] as? [[String: Any]] ?? []
    expect(!idVectors.isEmpty, "the shared id vectors load")
    for v in idVectors {
        expect(NativeRecurringInvoices.invoiceID(
            ownerID: vectors?["ownerID"] as? String ?? "", ruleID: v["ruleID"] as? String ?? "",
            occurrence: v["occurrence"] as? Int ?? 0, date: v["date"] as? String ?? "") == v["expected"] as? String,
            "the app and the server give an invoice the same id")
    }
    expect(id().hasPrefix("inv1788264000000_"), "the id carries noon UTC on the occurrence's date")
    expect(id().count <= 64 && id().allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") },
           "the server accepts the id (PDF upload: 64 characters, letters, digits, - and _)")
    expect(Set([id(), id(owner: "u2"), id(rule: "rule2"), id(occurrence: 2)]).count == 4,
           "accounts, plans and occurrences never share an id")
}

// Final review I1: "Cancel plan"/"Delete plan" on the maintenance-plan
// screen. The confirmation dialog's `isPresented` setter clears the tapped
// plan when the dialog dismisses (which it does right after a destructive
// button), so an alert that read that plan always saw nil and silently did
// nothing. The destructive target is its own state and survives the dismissal.
do {
    let tapped = rule(nextDue: "2026-09-01")
    let kinds: [NativeRecurringPlanActionState<Canonical.RecurringInvoice>.DestructiveKind] = [.cancelPlan, .deletePlan, .removeSavedCard]
    for kind in kinds {
        var state = NativeRecurringPlanActionState<Canonical.RecurringInvoice>()
        state.showActions(for: tapped)
        expect(state.isDialogPresented && state.isPresentingAnything, "I1 \(kind): the plan actions open")
        state.requestDestructive(kind, for: tapped)
        // SwiftUI then dismisses the dialog through its isPresented setter.
        state.dismissActions()
        expect(!state.isDialogPresented, "I1 \(kind): the dialog is dismissed")
        expect(state.isConfirming(kind), "I1 \(kind): the confirmation alert is presented")
        expect(kinds.filter { $0 != kind }.allSatisfy { !state.isConfirming($0) }, "I1 \(kind): only its own alert")
        expect(state.pendingDestructive?.rule.id == tapped.id,
               "I1 \(kind): the confirm action receives the tapped plan after the dialog dismissed")
        state.endConfirmation()
        expect(state.pendingDestructive == nil && !state.isPresentingAnything, "I1 \(kind): the target clears when the alert ends")
    }
    // Keep plan: the alert ends without an action; nothing is left presented.
    var kept = NativeRecurringPlanActionState<Canonical.RecurringInvoice>()
    kept.showActions(for: tapped)
    kept.requestDestructive(.deletePlan, for: tapped)
    kept.dismissActions()
    kept.endConfirmation()
    expect(!kept.isPresentingAnything, "I1: Keep plan leaves nothing presented")
    // L286.2 (Phase 12.00b.2-E, S3 rider): the same `actionRule` coupling
    // that caused I1 could still target the wrong plan (or no plan at all)
    // even after that fix — `requestDestructive` re-read the live
    // `actionRule` instead of the `confirmationDialog` closure's captured
    // `rule`. If `actionRule` is cleared or reassigned to a different plan
    // between the dialog opening and the destructive button's handler
    // running, the request must still act on the plan the closure captured,
    // not on whatever `actionRule` now holds.
    let other = rule(id: "rule-other", nextDue: "2026-09-01")
    var racedClear = NativeRecurringPlanActionState<Canonical.RecurringInvoice>()
    racedClear.showActions(for: tapped)
    racedClear.dismissActions() // actionRule is nil by the time the handler runs.
    racedClear.requestDestructive(.cancelPlan, for: tapped)
    expect(racedClear.pendingDestructive?.rule.id == tapped.id,
           "L286.2: a cleared actionRule still targets the dialog's captured rule")

    var racedReassigned = NativeRecurringPlanActionState<Canonical.RecurringInvoice>()
    racedReassigned.showActions(for: tapped)
    racedReassigned.showActions(for: other) // actionRule now points at a different plan.
    racedReassigned.requestDestructive(.cancelPlan, for: tapped)
    expect(racedReassigned.pendingDestructive?.rule.id == tapped.id,
           "L286.2: a reassigned actionRule still targets the dialog's captured rule, not the new one")

    // The screen drives both alerts from the surviving target, never from the
    // dialog's plan (which is nil by then).
    let viewURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("TradeReadyNative/NativeRecurringInvoicesView.swift")
    let view = (try? String(contentsOf: viewURL, encoding: .utf8)) ?? ""
    expect(!view.isEmpty, "I1: the plan screen source is readable")
    expect(!view.contains("if let rule = actionRule"), "I1: no alert reads the dialog's (already cleared) plan")
    expect(view.contains("NativeRecurringPlanActionState<Canonical.RecurringInvoice>"), "I1: the screen uses the action state")
    expect(view.contains("presenting: planActions.pendingDestructive"), "I1: the alerts present the destructive target")
    // L286.2 (Phase 12.00b.2-E fix round 1, Minor): the tests above pin the
    // `NativeRecurringPlanActionState` API only, never the view's actual call
    // sites — the I1 regression this class of bug came from was entirely in
    // the view's wiring, not the state machine. Pin both destructive buttons
    // passing the confirmationDialog closure's own `rule`, not a re-derived
    // `actionRule`.
    expect(view.contains("requestDestructive(.cancelPlan, for: rule)"),
           "L286.2: the Cancel plan button passes the dialog's captured rule explicitly")
    expect(view.contains("requestDestructive(.deletePlan, for: rule)"),
           "L286.2: the Delete plan button passes the dialog's captured rule explicitly")
    // Phase 24 §6.3: "Remove saved card" uses the same hand-off.
    expect(view.contains("requestDestructive(.removeSavedCard, for: rule)"),
           "P24: Remove saved card passes the dialog's captured rule explicitly")
    expect(view.contains("planActions.isConfirming(.removeSavedCard)"),
           "P24: the remove confirmation is driven by the action state")
    // Phase 24 §6.2: every editor save carries the plan's autopay choice.
    expect(view.components(separatedBy: "autopayEnabled: autopay").count - 1 == 2,
           "P24: both the create and the edit save pass autopayEnabled")
}

// Phase 24 §6.2: the manual initializer carries `autopayEnabled` (now a typed
// field, so it no longer rides `preservation`) and keeps unknown keys.
do {
    let source = decodeRule("""
    {"id":"rule-ap","customerId":"c1","customerName":"Acme","description":"Maintenance","amount":150,"dueDays":30,"cadence":"monthly","endCondition":"never","occurrenceCount":2,"nextDueDate":"2026-10-01","isActive":true,"createdAt":"2026-08-01","autoSendEnabled":false,"autopayEnabled":true,"futurePlanField":{"kept":1}}
    """)
    expect(source.autopayEnabled == true, "P24: autopayEnabled decodes")
    func rebuilt(_ rule: Canonical.RecurringInvoice, autopay: Bool?) -> Canonical.RecurringInvoice {
        Canonical.RecurringInvoice(
            id: rule.id, customerId: rule.customerId, customerName: rule.customerName,
            description: rule.description, amount: rule.amount, dueDays: rule.dueDays,
            cadence: rule.cadence, endCondition: rule.endCondition, endCount: rule.endCount,
            endDate: rule.endDate, occurrenceCount: rule.occurrenceCount,
            lastGeneratedDate: rule.lastGeneratedDate, nextDueDate: rule.nextDueDate,
            isActive: rule.isActive, createdAt: rule.createdAt, autoSendEnabled: rule.autoSendEnabled,
            autopayEnabled: autopay, preservation: rule.preservation)
    }
    func jsonObject(_ rule: Canonical.RecurringInvoice) -> NSDictionary? {
        (try? JSONEncoder().encode(rule)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? NSDictionary }
    }
    let sourceJSON = jsonObject(source)
    let same = jsonObject(rebuilt(source, autopay: source.autopayEnabled))
    expect(sourceJSON != nil && same == sourceJSON, "P24: an edit that keeps the choice re-encodes the plan exactly")
    let off = jsonObject(rebuilt(source, autopay: false))
    expect(off?["autopayEnabled"] as? Bool == false && off?["futurePlanField"] != nil,
           "P24: turning autopay off writes false and keeps unknown keys")
    let fresh = jsonObject(Canonical.RecurringInvoice(
        id: "rule-new", customerId: "c1", customerName: "Acme", description: "", amount: 90, dueDays: 30,
        cadence: "monthly", endCondition: "never", endCount: nil, endDate: nil, occurrenceCount: 0,
        lastGeneratedDate: nil, nextDueDate: "2026-10-01", isActive: true, createdAt: "2026-10-01",
        autoSendEnabled: false, autopayEnabled: nil))
    expect(fresh != nil && fresh?["autopayEnabled"] == nil, "P24: a new plan without autopay writes no key (absent means off)")

    // Generation never changes the plan's choice and never copies it to invoices.
    let generated = run(rules: [source], today: "2026-10-01")
    expect(generated.updatedRules.first?.autopayEnabled == true, "P24: generation keeps autopayEnabled on the advanced plan")
    let invoiceJSON = generated.newInvoices.first.flatMap { try? JSONEncoder().encode($0) }
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? NSDictionary }
    expect(invoiceJSON != nil && invoiceJSON?["autopayEnabled"] == nil, "P24: a generated invoice carries no autopay stamp")
}

print(failures == 0 ? "PASS: native recurring invoice tests" : "FAILED: \(failures) native recurring invoice test(s)")
if failures != 0 { exit(1) }
