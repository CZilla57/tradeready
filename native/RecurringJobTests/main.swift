import Foundation

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
    if !condition() {
        failures += 1
        print("FAIL: \(label)")
    }
}

private func expectEqual<T: Equatable>(_ actual: @autoclosure () -> T, _ expected: T, _ label: String) {
    let value = actual()
    guard value == expected else {
        failures += 1
        print("FAIL: \(label) — expected \(expected), got \(value)")
        return
    }
}

private var utcCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
}()

private func rule(
    id: String = "rj_test",
    cadence: String = "weekly",
    endCondition: String = "never",
    endCount: Int? = nil,
    endDate: String? = nil,
    occurrenceCount: Int = 1,
    lastGeneratedDate: String? = "2026-07-01",
    nextDueDate: String = "2026-07-08",
    isActive: Bool = true,
    jobCosts: String? = nil
) throws -> Canonical.RecurringJob {
    var fields = """
    "id":"\(id)","customerId":"c1","customerName":"Alice","title":"Lawn service",\
    "description":"","address":"1 Main St","notes":"","estimateTotal":100,\
    "laborHours":1,"laborRate":85,"materials":[],"materialMarkup":20,\
    "overhead":15,"margin":20,"cadence":"\(cadence)","endCondition":"\(endCondition)",\
    "occurrenceCount":\(occurrenceCount),"nextDueDate":"\(nextDueDate)",\
    "isActive":\(isActive ? "true" : "false"),"createdAt":"2026-06-01"
    """
    if let endCount { fields += ",\"endCount\":\(endCount)" }
    if let endDate { fields += ",\"endDate\":\"\(endDate)\"" }
    if let lastGeneratedDate { fields += ",\"lastGeneratedDate\":\"\(lastGeneratedDate)\"" }
    if let jobCosts { fields += ",\"jobCosts\":\(jobCosts)" }
    return try JSONDecoder().decode(Canonical.RecurringJob.self, from: Data("{\(fields)}".utf8))
}

private func existingJob(ruleID: String = "rj_test", occurrence: Int = 2) throws -> Canonical.Job {
    let data = Data("""
    {
      "id":"j1751000000000_\(ruleID)_\(occurrence)","customerId":"c1","customerName":"Alice",\
      "title":"Lawn service","description":"","status":"scheduled","address":"1 Main St",\
      "estimateTotal":100,"laborHours":1,"laborRate":85,"materials":[],\
      "materialMarkup":20,"overhead":15,"margin":20,"notes":"",\
      "scheduledDate":"2026-07-08","createdAt":"2026-07-08",\
      "recurringJobId":"\(ruleID)","occurrenceNumber":\(occurrence)
    }
    """.utf8)
    return try JSONDecoder().decode(Canonical.Job.self, from: data)
}

private func run(
    rules: [Canonical.RecurringJob],
    jobs: [Canonical.Job] = [],
    today: String
) -> NativeRecurringJobGeneration {
    NativeRecurringJobs.generate(
        rules: rules,
        jobs: jobs,
        today: today,
        makeJobID: { ruleID, occurrence in "jtest_\(ruleID)_\(occurrence)" },
        calendar: utcCalendar
    )
}

@main
struct RecurringJobTests {
    static func main() throws {
        // Due today: one scheduled occurrence carrying the rule's fields.
        do {
            let result = run(rules: [try rule()], today: "2026-07-08")
            expectEqual(result.newJobs.count, 1, "due rule generates one job")
            expect(result.didChange, "due rule marks didChange")
            let job = result.newJobs[0]
            expectEqual(job.scheduledDate, "2026-07-08", "occurrence is scheduled on the due date")
            expectEqual(job.status, "scheduled", "occurrence status is scheduled")
            expectEqual(job.recurringJobId, "rj_test", "occurrence links the rule")
            expectEqual(job.occurrenceNumber, 2, "occurrence number increments")
            expectEqual(job.customerId, "c1", "occurrence copies customer id")
            expectEqual(job.customerName, "Alice", "occurrence copies customer name")
            expectEqual(job.title, "Lawn service", "occurrence copies title")
            expectEqual(job.address, "1 Main St", "occurrence copies address")
            expectEqual(job.estimateTotal, Decimal(100), "occurrence copies pricing")
            expectEqual(job.laborRate, Decimal(85), "occurrence copies labor rate")
            expect(job.jobCosts == nil, "absent direct costs stay absent")
            expect(job.invoiceId == nil, "occurrence starts without an invoice")
            expect(job.scheduledStartTime == nil && job.scheduledEndTime == nil, "occurrence has no time window")
            expect(job.photos == nil && job.timeSessions == nil, "occurrence inherits no photos or time")
            expect(job.approval == nil && job.changeOrders == nil, "occurrence inherits no approvals or change orders")
            // Phase 32 (spec 2026-10-03 §3): an occurrence is never a sent
            // estimate, so it carries no valid-until date or key.
            expect(job.estimateSentAt == nil && job.estimateValidUntil == nil, "occurrence has no send stamp or valid-until date")
            let occurrenceJSON = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(job))) as? [String: Any]
            expect(occurrenceJSON != nil && occurrenceJSON?["estimateValidUntil"] == nil, "occurrence JSON has no estimateValidUntil key")
            expectEqual(result.updatedRules.count, 1, "due rule reports one updated rule")
            let updated = result.updatedRules[0]
            expectEqual(updated.occurrenceCount, 2, "rule occurrence count advances")
            expectEqual(updated.lastGeneratedDate, "2026-07-08", "rule stamps last generated date")
            expectEqual(updated.nextDueDate, "2026-07-15", "weekly rule advances seven days")
            expect(updated.isActive, "never-ending rule stays active")
        }

        // Stale dedupe: another device already generated this occurrence.
        do {
            let result = run(
                rules: [try rule()],
                jobs: [try existingJob()],
                today: "2026-07-08"
            )
            expectEqual(result.newJobs.count, 0, "stale dedupe creates no duplicate")
            expect(result.didChange, "stale dedupe still advances the rule")
            expectEqual(result.updatedRules.count, 1, "stale dedupe reports the advanced rule")
            expectEqual(result.updatedRules[0].occurrenceCount, 2, "stale rule converges occurrence count")
            expectEqual(result.updatedRules[0].nextDueDate, "2026-07-15", "stale rule converges next due date")
        }

        // Catch-up: four missed weekly occurrences all generate.
        do {
            let result = run(
                rules: [try rule(nextDueDate: "2026-07-01")],
                today: "2026-07-22"
            )
            expectEqual(result.newJobs.count, 4, "catch-up generates every missed occurrence")
            expectEqual(
                result.newJobs.map { $0.scheduledDate ?? "" },
                ["2026-07-01", "2026-07-08", "2026-07-15", "2026-07-22"],
                "catch-up occurrences land on their due dates"
            )
            expectEqual(
                result.newJobs.compactMap(\.occurrenceNumber),
                [2, 3, 4, 5],
                "catch-up occurrence numbers sequence"
            )
            expectEqual(result.updatedRules[0].occurrenceCount, 5, "catch-up advances past every occurrence")
            expectEqual(result.updatedRules[0].nextDueDate, "2026-07-29", "catch-up parks past today")
        }

        // Count end: already at the limit deactivates without generating.
        do {
            let result = run(
                rules: [try rule(endCondition: "count", endCount: 3, occurrenceCount: 3)],
                today: "2026-07-08"
            )
            expectEqual(result.newJobs.count, 0, "count end generates nothing")
            expect(!result.updatedRules[0].isActive, "count end deactivates the rule")
            expect(result.didChange, "count end still persists the deactivation")
        }

        // Count end mid-catch-up: generates through the limit, then stops.
        do {
            let result = run(
                rules: [try rule(
                    endCondition: "count",
                    endCount: 4,
                    occurrenceCount: 1,
                    nextDueDate: "2026-07-01"
                )],
                today: "2026-07-22"
            )
            expectEqual(result.newJobs.count, 3, "count end generates through the limit only")
            expect(!result.updatedRules[0].isActive, "count end deactivates after the final occurrence")
            expectEqual(result.updatedRules[0].occurrenceCount, 4, "count end stops exactly at the limit")
        }

        // Date end: a past end date deactivates without generating.
        do {
            let result = run(
                rules: [try rule(endCondition: "date", endDate: "2026-07-07")],
                today: "2026-07-08"
            )
            expectEqual(result.newJobs.count, 0, "date end generates nothing")
            expect(!result.updatedRules[0].isActive, "date end deactivates the rule")
        }

        // Date end mid-catch-up: the end date itself still generates.
        do {
            let result = run(
                rules: [try rule(
                    endCondition: "date",
                    endDate: "2026-07-08",
                    occurrenceCount: 1,
                    nextDueDate: "2026-07-01"
                )],
                today: "2026-07-22"
            )
            expectEqual(
                result.newJobs.map { $0.scheduledDate ?? "" },
                ["2026-07-01", "2026-07-08"],
                "the end date itself still generates"
            )
            expect(!result.updatedRules[0].isActive, "the day after the end date deactivates")
        }

        // Paused: an inactive rule is skipped entirely.
        do {
            let result = run(rules: [try rule(isActive: false)], today: "2026-07-08")
            expectEqual(result.newJobs.count, 0, "paused rule generates nothing")
            expectEqual(result.updatedRules.count, 0, "paused rule reports no updates")
            expect(!result.didChange, "paused rule leaves no work to persist")
        }

        // Not yet due: generates nothing.
        do {
            let result = run(rules: [try rule(nextDueDate: "2026-07-15")], today: "2026-07-08")
            expect(!result.didChange, "a rule due in the future leaves no work to persist")
        }

        // Month end: monthly from Jan 31 falls on Feb 28, not March 3.
        do {
            let result = run(
                rules: [try rule(
                    cadence: "monthly",
                    occurrenceCount: 0,
                    lastGeneratedDate: nil,
                    nextDueDate: "2026-01-31"
                )],
                today: "2026-01-31"
            )
            expectEqual(result.newJobs.count, 1, "overflow month still generates")
            expectEqual(result.newJobs[0].scheduledDate, "2026-01-31", "overflow occurrence keeps its due date")
            expectEqual(
                result.updatedRules[0].nextDueDate,
                "2026-02-28",
                "a short month uses its last day, so no visit is skipped"
            )
        }

        // Optional direct costs ride along only when the rule carries them.
        do {
            let withCosts = try rule(jobCosts: """
            [{"id":"jc1","label":"Filter","category":"materials","quantity":1,\
            "unitCost":12,"markupPercent":0,"markupPolicy":"none",\
            "taxable":false,"customerVisible":true}]
            """)
            let carrying = run(rules: [withCosts], today: "2026-07-08")
            expectEqual(carrying.newJobs[0].jobCosts?.count, 1, "rule direct costs copy onto the occurrence")
            let plain = run(rules: [try rule()], today: "2026-07-08")
            expect(plain.newJobs[0].jobCosts == nil, "rules without direct costs stay without them")
        }

        // Phase 21 (spec 2026-10-02-properties-equipment-design.md §3): every
        // occurrence is at the rule's property; a rule without one stays
        // without, and occurrences still start with fresh preservation.
        do {
            var atProperty = try rule()
            atProperty.propertyId = "pr1759500000000_rental"
            let linked = run(rules: [atProperty], today: "2026-07-22")
            expect(!linked.newJobs.isEmpty && linked.newJobs.allSatisfy { $0.propertyId == "pr1759500000000_rental" },
                   "occurrences carry the rule's propertyId")
            expectEqual(linked.updatedRules.first?.propertyId, "pr1759500000000_rental", "the advanced rule keeps its property")
            let unlinked = run(rules: [try rule()], today: "2026-07-08")
            expect(unlinked.newJobs[0].propertyId == nil, "a rule without a property generates unlinked jobs")
            expect(linked.newJobs.allSatisfy { $0.preservation.unknownFields.isEmpty },
                   "occurrences still start with fresh preservation")
        }

        // The vectors backend-workers/tests/recurring.test.cjs also checks.
        do {
            func fields(_ value: Canonical.JSONValue?) -> [String: Canonical.JSONValue] {
                if case let .object(o)? = value { return o } else { return [:] }
            }
            func list(_ value: Canonical.JSONValue?) -> [[String: Canonical.JSONValue]] {
                if case let .array(a)? = value { return a.map { fields($0) } } else { return [] }
            }
            func text(_ value: Canonical.JSONValue?) -> String { if case let .string(s)? = value { return s } else { return "" } }
            func int(_ value: Canonical.JSONValue?) -> Int? {
                if case let .number(n)? = value { return NSDecimalNumber(decimal: n).intValue } else { return nil }
            }
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures/recurring-vectors.json")
            let vectors = fields(try JSONDecoder().decode(Canonical.JSONValue.self, from: Data(contentsOf: url)))
            let owner = text(vectors["ownerID"])
            let nextDates = list(vectors["nextDates"]), ids = list(vectors["visitIDs"]), numbers = list(vectors["invoiceNumbers"])
            expect(nextDates.count > 5 && !ids.isEmpty && !numbers.isEmpty, "the shared vectors load")
            for v in nextDates {
                expectEqual(RecurrenceRules.nextDate(after: text(v["from"]), cadence: RecurrenceCadence(rawValue: text(v["cadence"]))!,
                                                     anchorDay: int(v["anchorDay"]), calendar: utcCalendar),
                            text(v["expected"]), "vector: \(text(v["from"])) \(text(v["cadence"]))")
            }
            for v in ids {
                expectEqual(NativeRecurringJobs.jobID(ownerID: owner, ruleID: text(v["ruleID"]), occurrence: int(v["occurrence"])!),
                            text(v["expected"]), "vector: visit id")
            }
            for v in numbers {
                guard case let .array(existing)? = v["existing"] else { expect(false, "vector: existing numbers"); continue }
                let options = InvoiceNumberOptions(prefix: v["prefix"].map { text($0) }, startingNumber: int(v["start"]).map(Double.init))
                expectEqual(InvoiceNumberRules.nextNumber(existingNumbers: existing.map { $0 == .null ? nil : text($0) }, options: options),
                            text(v["expected"]), "vector: invoice number")
            }
            let visit = fields(vectors["visit"])
            let visitRule = try JSONDecoder().decode(Canonical.RecurringJob.self, from: JSONEncoder().encode(visit["rule"]))
            let made = NativeRecurringJobs.generate(
                rules: [visitRule], jobs: [], today: text(visit["today"]),
                makeJobID: { NativeRecurringJobs.jobID(ownerID: owner, ruleID: $0, occurrence: $1) }, calendar: utcCalendar).newJobs
            expectEqual(made.count, 1, "vector: one visit is due")
            let encoded = try JSONDecoder().decode(Canonical.JSONValue.self, from: JSONEncoder().encode(made[0]))
            expectEqual(fields(encoded).filter { $0.value != .null }, fields(visit["expected"]), "vector: the app and the server build the same visit")
        }

        // Through the date the server covered, a missing visit is one the
        // owner deleted: the rule moves on and nothing is created.
        do {
            var covered = try rule(nextDueDate: "2026-07-08")
            covered.preservation.unknownFields["visitPlan"] = .object(["through": .string("2026-07-15"), "key": .string("k")])
            let result = run(rules: [covered], today: "2026-07-22")
            expectEqual(result.newJobs.map { $0.scheduledDate ?? "" }, ["2026-07-22"], "only visits past the server's date are created")
            expectEqual(result.newJobs.compactMap(\.occurrenceNumber), [4], "the covered visits keep their numbers")
            expectEqual(result.updatedRules[0].nextDueDate, "2026-07-29", "the rule still advances")
        }

        // Resuming skips the dates that passed, and they don't use up a limit.
        do {
            var paused = try rule(endCondition: "count", endCount: 5, nextDueDate: "2026-07-08", isActive: false)
            paused.preservation.unknownFields["visitPlan"] = .object(["through": .null])
            let resumed = NativeRecurringJobs.resumed(paused, jobs: [try existingJob(occurrence: 3)], today: "2026-07-29", calendar: utcCalendar)
            expect(resumed.isActive, "resumed: active")
            expectEqual(resumed.nextDueDate, "2026-07-29", "resumed: today's visit is still due")
            expectEqual(resumed.occurrenceCount, 4, "resumed: skipped dates keep their numbers")
            expectEqual(resumed.endCount, 7, "resumed: two skipped visits don't count, the one kept on the calendar does")
            expect(resumed.preservation.unknownFields["visitPlan"] == nil, "resumed: the server works it out again")
            let soon = NativeRecurringJobs.resumed(paused, jobs: [], today: "2026-07-02", calendar: utcCalendar)
            expectEqual(soon.nextDueDate, "2026-07-08", "resumed before the next date: nothing is skipped")
            expectEqual(soon.endCount, 5, "resumed before the next date: same limit")
        }

        if failures == 0 {
            print("RecurringJobTests: PASS")
        } else {
            print("RecurringJobTests: FAIL (\(failures))")
            exit(1)
        }
    }
}
