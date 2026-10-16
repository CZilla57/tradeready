import Foundation

// MARK: - Coach complexity gate (coach on-device model, spec section 4)
//
// Pure, deterministic, table-driven decision: is the user's latest coach
// message too complex for Apple's on-device model? `classify` returns the
// first rule that fires (nil means simple, so the turn may run on-device).
// Spec: docs/superpowers/specs/2026-10-16-coach-on-device-model-design.md
// section 4 (rules in 4.2, pinned built-in prompts in 4.3). A rule edit that
// changes any 4.3 row must change that table in the same review.
//
// Matching reads the latest user message only. Earlier turns are covered by
// the `depth` rule. Matching is case-insensitive and on word boundaries, so
// "taxi" does not match "tax". Each term also matches with an inflection
// suffix at the word end: s, es, d, ed, ing ("charge" matches "charges",
// "charged" and "charging"; "lien" matches "liens"; "write-off" matches
// "write-offs"). The suffix is applied to the last word of a multi-word
// term. A trailing `*` in a table entry means a prefix match at a word start
// instead ("deduct*" matches "deductible" but not "undeductible"). A space
// inside an entry matches any run of whitespace.
//
// Every word list is a `static let` so tuning is a one-line edit.

enum NativeCoachComplexityRule: String, Equatable, Sendable {
    case pricing, tax, math, length, multiPart, depth
}

enum NativeCoachComplexity {
    // MARK: Tables

    /// `pricing`: any of these words fires on its own.
    static let pricingTerms: [String] = [
        "price", "pricing", "priced", "charge", "bid", "markup", "margin",
        "itemize", "itemized", "how much",
    ]
    /// `pricing`: one of these fires only together with a build verb.
    static let estimateTerms: [String] = ["estimate", "quote"]
    static let buildVerbs: [String] = [
        "write", "create", "draft", "build", "put together", "make", "prepare", "revise", "update",
    ]
    static let taxTerms: [String] = [
        "tax", "taxes", "irs", "deduct*", "write-off", "write off", "1099", "w-2", "llc", "s-corp",
        "depreciat*", "legal", "lawsuit", "lien", "contract", "insurance", "liability",
    ]
    static let mathTerms: [String] = [
        "calculate", "compute", "break-even", "breakeven", "forecast", "projection", "roi",
        "what percent", "how many hours",
    ]

    /// `math`: this many separate numeric figures fire the rule.
    static let figureThreshold = 3
    /// `length`: strictly more characters than this fires the rule.
    static let maxSimpleLength = 500
    /// `multiPart`: this many "?" (or list lines) fire the rule.
    static let multiPartThreshold = 3
    /// `depth`: strictly more earlier messages than this fires the rule.
    static let maxPriorMessages = 8

    /// A figure is a run of digits, with thousands commas and an optional
    /// decimal part ("1,200.50" is one figure). `$`/`%` do not matter, so
    /// "5h 30m" is two figures and "2026-10-16" is three. The "1." / "2)"
    /// marker of a numbered list line is not a figure.
    private static let figurePattern = #"\d+(?:,\d{3})*(?:\.\d+)?"#
    /// A list line starts (after indentation) with a bullet or "1."/"1)"
    /// numbering, followed by whitespace and text.
    private static let numberMarkerPattern = #"^[ \t]*\d{1,3}[.)](?=[ \t]+\S)"#
    private static let listLinePattern = #"^[ \t]*(?:[-*\u2022]|\d{1,3}[.)])[ \t]+\S"#

    // MARK: Classify

    static func classify(latest: String, priorMessageCount: Int) -> NativeCoachComplexityRule? {
        if matches(pricingRegex, latest)
            || (matches(estimateRegex, latest) && matches(buildVerbRegex, latest)) {
            return .pricing
        }
        if matches(taxRegex, latest) { return .tax }
        if matches(mathRegex, latest) || count(figureRegex, withoutNumberMarkers(latest)) >= figureThreshold { return .math }
        if latest.count > maxSimpleLength { return .length }
        if latest.filter({ $0 == "?" }).count >= multiPartThreshold
            || count(listLineRegex, latest) >= multiPartThreshold {
            return .multiPart
        }
        if priorMessageCount > maxPriorMessages { return .depth }
        return nil
    }

    // MARK: Matching

    private static let pricingRegex = wordRegex(pricingTerms)
    private static let estimateRegex = wordRegex(estimateTerms)
    private static let buildVerbRegex = wordRegex(buildVerbs)
    private static let taxRegex = wordRegex(taxTerms)
    private static let mathRegex = wordRegex(mathTerms)
    private static let figureRegex = try! NSRegularExpression(pattern: figurePattern)
    private static let numberMarkerRegex = try! NSRegularExpression(
        pattern: numberMarkerPattern, options: [.anchorsMatchLines]
    )
    private static let listLineRegex = try! NSRegularExpression(
        pattern: listLinePattern, options: [.anchorsMatchLines]
    )

    private static func wordRegex(_ terms: [String]) -> NSRegularExpression {
        let alternatives = terms.map { term -> String in
            let wildcard = term.hasSuffix("*")
            let stem = wildcard ? String(term.dropLast()) : term
            var words = stem.split(separator: " ").map { String($0) }
            guard let last = words.popLast() else { return "" }
            let head = words.map { NSRegularExpression.escapedPattern(for: $0) + #"\s+"# }.joined()
            if wildcard { return head + NSRegularExpression.escapedPattern(for: last) + #"\w*"# }
            // "charge" -> charge, charges, charged, charging (final "e" is dropped before "ing").
            if last.hasSuffix("e") {
                let base = NSRegularExpression.escapedPattern(for: String(last.dropLast()))
                return head + base + #"(?:e(?:s|d)?|ing)"#
            }
            return head + NSRegularExpression.escapedPattern(for: last) + #"(?:s|es|d|ed|ing)?"#
        }
        return try! NSRegularExpression(
            pattern: #"\b(?:"# + alternatives.joined(separator: "|") + #")\b"#,
            options: [.caseInsensitive]
        )
    }

    private static func withoutNumberMarkers(_ text: String) -> String {
        numberMarkerRegex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: ""
        )
    }

    private static func count(_ regex: NSRegularExpression, _ text: String) -> Int {
        regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        count(regex, text) > 0
    }
}
