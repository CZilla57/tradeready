import Foundation

// Coach complexity gate tests (spec 2026-10-16-coach-on-device-model-design.md
// section 4). Covers every rule (positive + negative), word-boundary cases, the
// first-match-wins order, and every row of the spec 4.3 table.
//
// Quick-prompt rows classify the real NativeCoachQuickPrompts output. Insight
// rows (NativeTodayInsights.swift) pin literal strings built from the coachPrompt
// templates with sample values, plus a source guard that reads the file from disk
// and fails if a template's fixed text changes (compiling the real file would
// pull in a 16-file dependency closure and a large input fixture).

private var failures = 0

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    if actual != expected { failures += 1; print("FAIL: \(label) — expected \(String(describing: expected)), got \(String(describing: actual))") }
}

private func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
    if !condition() { failures += 1; print("FAIL: \(label)") }
}

private typealias Rule = NativeCoachComplexityRule

private func classify(_ text: String, prior: Int = 0) -> Rule? {
    NativeCoachComplexity.classify(latest: text, priorMessageCount: prior)
}

/// Asserts `text` is classified as `rule` (nil = simple).
private func check(_ text: String, _ rule: Rule?, prior: Int = 0, _ label: String? = nil) {
    expectEqual(classify(text, prior: prior), rule, label ?? "\"\(text.prefix(60))\"")
}

// MARK: - pricing

private func testPricing() {
    for word in ["price", "pricing", "priced", "charge", "bid", "markup", "margin", "itemize", "itemized", "how much"] {
        check("Tell me about the \(word) here", .pricing, "pricing word: \(word)")
        check("TELL ME ABOUT THE \(word.uppercased()) HERE", .pricing, "pricing word, upper case: \(word)")
    }
    check("How    much should I ask?", .pricing, "multi-word term tolerates extra whitespace")
    for verb in ["write", "create", "draft", "build", "put together", "make", "prepare", "revise", "update"] {
        check("Please \(verb) an estimate for the Smith job", .pricing, "estimate + \(verb)")
        check("Please \(verb) a quote for the Smith job", .pricing, "quote + \(verb)")
    }
    // Negatives.
    check("Is my estimate ready?", nil, "estimate without a build verb is simple")
    check("Thanks for the quote", nil, "quote without a build verb is simple")
    check("Draft a thank-you text", nil, "build verb without estimate/quote is simple")
    check("Which bidder won the rabbit race", nil, "bidder and rabbit do not match bid")
    check("My pricey truck broke down", nil, "pricey does not match price")
    check("Show me the estimated total", nil, "estimated without a build verb is simple")
    check("What should my prices be?", .pricing, "prices matches price")
    check("How do I handle charges", .pricing, "charges matches charge")
    check("Write two quotes", .pricing, "quotes + write")
    check("Preparing estimates today", .pricing, "estimates + preparing")
    check("Drafting a quote", .pricing, "quote + drafting (final e dropped)")
    check("I am quoting Bob and writing it up", .pricing, "quoting + writing (final e dropped before ing)")
}

// MARK: - tax

private func testTax() {
    let terms = [
        "tax", "taxes", "irs", "deductible", "deduction", "deducting", "write-off", "write off", "1099",
        "w-2", "llc", "s-corp", "depreciation", "depreciate", "legal", "lawsuit", "lien", "contract",
        "insurance", "liability",
    ]
    for word in terms {
        check("Question about \(word) today", .tax, "tax term: \(word)")
        check("QUESTION ABOUT \(word.uppercased()) TODAY", .tax, "tax term, upper case: \(word)")
    }
    check("Can I deduct this?", .tax, "deduct* matches the bare stem")
    check("Is a Write  Off allowed", .tax, "write off tolerates extra whitespace")
    // Negatives and word boundaries.
    check("Call a taxi to the shop", nil, "taxi does not match tax")
    check("Syntax of the text", nil, "syntax does not match tax")
    check("My taxonomy is fine", nil, "taxonomy does not match tax")
    check("An undeductible thing", nil, "wildcard is a prefix at a word start, not a substring")
    check("A predepreciated tool", nil, "depreciat* does not match mid-word")
    check("Hospital liens aside, hello", .tax, "liens matches lien")
    check("Write-offs are fun", .tax, "write-offs matches write-off")
    check("They taxed it", .tax, "taxed matches tax")
    check("Illegal parking", nil, "illegal does not match legal")
    check("Wallcovering llcs", .tax, "llcs matches llc")
    check("A taxicab and taxis", nil, "taxicab and taxis do not match tax")
}

// MARK: - math

private func testMath() {
    for term in ["calculate", "compute", "break-even", "breakeven", "forecast", "projection", "roi", "what percent", "how many hours"] {
        check("Please \(term) for me", .math, "math term: \(term)")
        check("PLEASE \(term.uppercased()) FOR ME", .math, "math term, upper case: \(term)")
    }
    check("Does the android app work", nil, "android does not match roi")
    check("The computer is slow", nil, "computer does not match compute")
    check("It is a forecaster", nil, "forecaster does not match forecast")
    check("Computing it and forecasts", .math, "computing and forecasts match")
    // Figures.
    check("I did 3 jobs for 450 and 200 dollars", .math, "three bare figures")
    check("Paid $50, $60 and $70", .math, "three $ figures")
    check("Margin of 10%, 20% and 30%", .pricing, "pricing outranks math")
    check("Rates of 10%, 20% and 30% apply", .math, "three % figures")
    check("Jobs of $1,200.50, $3,400 and $5", .math, "thousands commas and decimals are one figure each")
    check("I had 2 calls and then $1,200", nil, "two figures stay simple")
    check("One job for $1,200.50 total", nil, "1,200.50 is a single figure")
    check("Call me at 5h 30m or 4h", .math, "digits adjacent to letters still count")
    check("Dated 2026-10-16", .math, "an ISO date counts as three figures")
    check("Meeting on Oct 20, 2026", nil, "a medium date is two figures")
}

// MARK: - length, multiPart, depth

private func testLength() {
    let at500 = String(repeating: "a", count: 500)
    let at501 = String(repeating: "a", count: 501)
    check(at500, nil, "exactly 500 characters is simple")
    check(at501, .length, "501 characters is length")
    check(String(repeating: "é", count: 501), .length, "length counts characters, not bytes")
    check(String(repeating: "é", count: 500), nil, "500 multi-byte characters is simple")
    check(String(repeating: "word ", count: 120), .length, "600 characters of plain words")
}

private func testMultiPart() {
    check("What? Why? When?", .multiPart, "three question marks")
    check("What? Why?", nil, "two question marks")
    check("- a\n- b\n- c", .multiPart, "three hyphen bullets")
    check("* a\n* b\n* c", .multiPart, "three star bullets")
    check("\u{2022} a\n\u{2022} b\n\u{2022} c", .multiPart, "three dot bullets")
    // The "1." / "2)" markers are ignored when counting figures for `math`.
    check("1. a\n2. b\n3. c", .multiPart, "three 1. numbered lines are multiPart, markers are not figures")
    check("1) a\n2) b\n3) c", .multiPart, "three 1) numbered lines are multiPart")
    check("1. a 5\n2. b 6\n3. c 7", .math, "figures in the item text still count")
    check("Plan:\n  - a\n  - b\n  - c", .multiPart, "indented bullets")
    check("- a\n- b", nil, "two bullets")
    check("1. a\n2. b", nil, "two numbered lines")
    check("-fast\n-slow\n-big", nil, "hyphen without a following space is not a bullet")
    check("*bold*\n*bold*\n*bold*", nil, "emphasis markers are not bullets")
    check("1.5 hours\n2.5 hours", nil, "decimals are not numbering")
    check("a - b - c - d", nil, "inline hyphens are not bullets")
    check("- a\r\n- b\r\n- c", .multiPart, "CRLF line endings")
}

private func testDepth() {
    check("Hello there", nil, prior: 8, "8 prior messages is simple")
    check("Hello there", .depth, prior: 9, "9 prior messages is depth")
    check("Hello there", nil, prior: 0, "no prior messages is simple")
}

private func testOrder() {
    check("What is the price? Is it tax? Why?", .pricing, prior: 20, "pricing beats tax, multiPart, depth")
    check("Is it tax related? Why? When?", .tax, prior: 20, "tax beats multiPart and depth")
    check("Calculate it? Why? When?", .math, prior: 20, "math beats multiPart and depth")
    check(String(repeating: "a", count: 501) + "? ? ?", .length, prior: 20, "length beats multiPart and depth")
    check("a? b? c?", .multiPart, prior: 20, "multiPart beats depth")
    check("a", .depth, prior: 20, "depth last")
    check("Is a lien in the 5, 6 and 7?", .tax, "tax beats math figures")
}

// MARK: - Inflections (pinned decision: optional s, es, d, ed, ing suffix)

private func testInflections() {
    check("They charged me for it", .pricing, "charged matches charge")
    check("The charges are odd", .pricing, "charges matches charge")
    check("Charging too little", .pricing, "charging matches charge")
    check("What do I charge?", .pricing, "charge matches itself")
    check("Quotes need drafting", .pricing, "quotes + drafting")
    check("The chargeable thing", nil, "a suffix outside the list does not match")
    check("The pricey one", nil, "pricey does not match price")
    check("Bidder wins", nil, "bidder does not match bid")
}

// MARK: - Spec 4.3: quick prompts (real NativeCoachQuickPrompts output)

private func snapshot(overdueCount: Int, overdueTotal: Decimal, avgCompletedJobValue: Decimal) -> NativeBusinessSnapshot {
    NativeBusinessSnapshot(
        asOf: "2026-09-22",
        aggregate: NativeBusinessSnapshotAggregate(
            revenueThisMonth: 0, revenueLastMonth: 0, outstandingTotal: 0,
            overdueTotal: overdueTotal, overdueCount: overdueCount, activeJobsByStatus: [:],
            totalCustomers: 0, topCustomers: [], avgCompletedJobValue: avgCompletedJobValue
        ),
        tax: nil, leadSources: nil, referrals: nil
    )
}

private func testQuickPromptRows() {
    var seen = Set<String>()
    // With overdue invoices and an average job value: overdue + profit variants.
    // Without either: estimate + price variants. Month and unpaid appear in both.
    let withData = NativeCoachQuickPrompts.quickPrompts(
        snapshot: snapshot(overdueCount: 3, overdueTotal: 4500, avgCompletedJobValue: 1800)
    )
    let without = NativeCoachQuickPrompts.quickPrompts(snapshot: snapshot(overdueCount: 0, overdueTotal: 0, avgCompletedJobValue: 0))
    let expected: [String: Rule?] = [
        "overdue": nil,
        "estimate": .pricing,
        "profit": .pricing,
        "price": .pricing,
        "month": nil,
        "unpaid": nil,
    ]
    for prompt in withData + without {
        seen.insert(prompt.id)
        guard let want = expected[prompt.id] else {
            failures += 1; print("FAIL: unexpected quick prompt id \(prompt.id)"); continue
        }
        expectEqual(classify(prompt.text), want, "quick prompt \(prompt.id): \(prompt.text.prefix(50))")
    }
    expectEqual(seen, Set(expected.keys), "all six quick prompts were exercised")
    // The overdue prompt stays simple even with a four-digit total and plural invoices.
    let big = NativeCoachQuickPrompts.quickPrompts(
        snapshot: snapshot(overdueCount: 12, overdueTotal: 25000, avgCompletedJobValue: 0)
    )
    expectEqual(classify(big[2].text), nil, "overdue prompt with 12 invoices and $25000 is still simple")
}

// MARK: - Spec 4.3: Today insight prompts (literals built from the templates)

private func testInsightRows() {
    // NativeTodayInsights.swift:197 labor overrun. Values: liveLabel "5h 30m",
    // laborHint "4h", rate $85.00/hr, estimate total $1,200.
    func laborOverrun(live: String, hint: String) -> String {
        "I'm working on 'Kitchen remodel' and I've logged \(live) against a " +
            "\(hint) labor estimate at $85.00/hr " +
            "(estimate total $1,200). How should I handle " +
            "the overrun — talk to the customer now, absorb it, or adjust the bill?"
    }
    check(laborOverrun(live: "5h 30m", hint: "4h"), .math, "insight labor overrun")
    check(laborOverrun(live: "45m", hint: "30m"), .math, "insight labor overrun, minutes only (still 3+ figures)")

    // :265 low margin.
    check(
        "My estimate for 'Kitchen remodel' totals $2,499: " +
            "labor $1,000, materials $900, " +
            "overhead $300 at 15%. That leaves " +
            "$299 profit — about 12% margin vs " +
            "my 20% target. Should I raise the price, trim costs, or take it as-is?",
        .pricing, "insight low margin"
    )

    // :477 quote expiring (single).
    for phrase in ["today", "tomorrow", "in 7 days"] {
        check(
            "My estimate for 'Kitchen remodel' ($1,200) to Jane Smith expires \(phrase) " +
                "and they haven't answered. What's a good follow-up, and should I extend it?",
            nil, "insight quote expiring (\(phrase))"
        )
    }

    // :592 maintenance due (with and without a last-job title).
    check(
        "It's been 14 months since I did 'AC tune-up' for " +
            "Jane. Draft a short, friendly check-in text offering to schedule their next service.",
        nil, "insight maintenance due (with last job)"
    )
    check(
        "It's been 14 months since I did a job for " +
            "Jane. Draft a short, friendly check-in text offering to schedule their next service.",
        nil, "insight maintenance due (no last job)"
    )

    // :639 warranty expiring.
    check(
        "Jane's water heater warranty ends Oct 20, 2026. Draft a short, friendly text offering " +
            "a maintenance plan before it runs out.",
        nil, "insight warranty expiring"
    )

    // :781 referral thanks.
    check(
        "Help me write a short thank-you text to Jane Smith for referring Bob Jones.",
        nil, "insight referral thanks"
    )
}

/// Reads NativeTodayInsights.swift and fails if a pinned template's fixed text
/// changes, so the literals above cannot drift from the source silently. If a
/// fragment fails, re-derive the literal in testInsightRows and re-check 4.3.
private func testInsightSourceGuard(rootDir: String) {
    let path = rootDir + "/native/TradeReadyNative/Domain/NativeTodayInsights.swift"
    guard let source = try? String(contentsOfFile: path, encoding: .utf8) else {
        failures += 1; print("FAIL: cannot read \(path)"); return
    }
    let fragments: [(String, [String])] = [
        ("labor overrun", [
            "I'm working on '\\(job.title)' and I've logged \\(liveLabel) against a ",
            "\\(laborHint) labor estimate at \\(formatMoney(double(job.laborRate)))/hr ",
            "(estimate total \\(formatQuote(double(job.estimateTotal)))). How should I handle ",
            "the overrun — talk to the customer now, absorb it, or adjust the bill?",
        ]),
        ("low margin", [
            "My estimate for '\\(worst.job.title)' totals \\(formatQuote(estimateTotal)): ",
            "labor \\(formatQuote(worst.laborCost)), materials \\(formatQuote(worst.materialCost)), ",
            "overhead \\(formatQuote(worst.overheadAt)) at \\(overheadLabel)%. That leaves ",
            "\\(formatQuote(worst.profit)) profit — about \\(fixed(worst.impliedPct, 0))% margin vs ",
            "my \\(targetLabel)% target. Should I raise the price, trim costs, or take it as-is?",
        ]),
        ("quote expiring", [
            "My estimate for '\\(job.title)' (\\(amount)) to \\(job.customerName) expires \\(phrase) ",
            "and they haven't answered. What's a good follow-up, and should I extend it?",
        ]),
        ("maintenance due", [
            "It's been \\(entry.months) months since I did\\(hasLastTitle ? \" '\\(entry.lastTitle)'\" : \" a job\") for ",
            "\\(firstName). Draft a short, friendly check-in text offering to schedule their next service.",
        ]),
        ("warranty expiring", [
            "\\(firstName)'s \\(type) warranty ends \\(date). Draft a short, friendly text offering ",
            "a maintenance plan before it runs out.",
        ]),
        ("referral thanks", [
            "Help me write a short thank-you text to \\(referrerName) for referring \\(referredName).",
        ]),
    ]
    for (name, parts) in fragments {
        for fragment in parts {
            expect(source.contains(fragment), "source guard: \(name) template changed — missing: \(fragment)")
        }
    }
}

// MARK: - Runner

let rootDir: String = {
    if CommandLine.arguments.count > 1 { return CommandLine.arguments[1] }
    // native/CoachComplexityTests/main.swift -> repo root
    return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
}()

testPricing()
testTax()
testMath()
testLength()
testMultiPart()
testDepth()
testOrder()
testInflections()
testQuickPromptRows()
testInsightRows()
testInsightSourceGuard(rootDir: rootDir)

if failures == 0 {
    print("CoachComplexityTests: all checks passed")
} else {
    print("CoachComplexityTests: \(failures) failure(s)")
    exit(1)
}
