import Foundation

/// Why a quote-options edit was refused. Validation cases follow the limits in
/// docs/superpowers/specs/2026-10-02-quote-options-design.md §2.1.
enum NativeQuoteOptionsError: Error, Equatable {
    /// The job has no `quoteOptions` (a single-total estimate).
    case noOptions
    /// `startOptions` on a job that already has options.
    case alreadyHasOptions
    /// Invariant M3: options are read-only once accepted or once the customer
    /// approved the estimate.
    case readOnly
    case tierNotFound
    case addOnNotFound
    /// A fourth tier (max 3).
    case tierLimitReached
    /// Deleting below two tiers; use `removeOptions(job:keepingTierID:)`.
    case tierMinimumReached
    /// An eleventh add-on (max 10).
    case addOnLimitReached
    /// Tier name empty or longer than 60 characters.
    case invalidTierName
    /// Tier description longer than 300 characters.
    case tierDescriptionTooLong
    /// Add-on label empty or longer than 80 characters.
    case invalidAddOnLabel
    /// Add-on description longer than 200 characters.
    case addOnDescriptionTooLong
    /// Add-on price not > 0, above 1,000,000, or finer than cents.
    case invalidAddOnPrice
    /// Add-on internal cost negative, above 1,000,000, or finer than cents.
    case invalidAddOnCost
    /// The job is past the estimate stage (not `lead` or `estimate_sent`),
    /// so options can no longer be started or edited.
    case notAnEstimate
}

extension NativeQuoteOptionsError: LocalizedError {
    /// Owner-facing copy; `AppStore` publishes it unprefixed.
    var errorDescription: String? {
        switch self {
        case .noOptions: "This estimate has no options."
        case .alreadyHasOptions: "This estimate already has options."
        case .readOnly: "The customer has chosen, so the options can no longer be changed."
        case .tierNotFound: "That option no longer exists. Nothing was changed."
        case .addOnNotFound: "That add-on no longer exists. Nothing was changed."
        case .tierLimitReached: "An estimate can have at most 3 options."
        case .tierMinimumReached: "Options need at least 2 choices. Use Remove options to go back to a single price."
        case .addOnLimitReached: "An estimate can have at most 10 add-ons."
        case .invalidTierName: "Give the option a name of up to 60 characters."
        case .tierDescriptionTooLong: "Keep the option description to 300 characters or fewer."
        case .invalidAddOnLabel: "Give the add-on a name of up to 80 characters."
        case .addOnDescriptionTooLong: "Keep the add-on description to 200 characters or fewer."
        case .invalidAddOnPrice: "Enter an add-on price above $0 and up to $1,000,000."
        case .invalidAddOnCost: "Enter an internal cost from $0 up to $1,000,000, or leave it blank."
        case .notAnEstimate: "Options can only be changed while the job is a lead or an estimate awaiting a reply."
        }
    }
}

/// The §3 selection errors. Raw values are the shared fixture's error codes
/// (`native/QuoteOptionsTests/Fixtures/quote-selection-vectors.json`).
enum NativeQuoteSelectionError: String, Error, Equatable {
    case chooseOption = "choose_option"
    case invalidAddOns = "invalid_addons"

    /// The Worker's 400 copy for the same rule.
    var message: String {
        switch self {
        case .chooseOption: "Please choose an option."
        case .invalidAddOns: "Invalid add-on selection."
        }
    }
}

/// Owner-entered add-on fields, validated by `NativeQuoteOptions.validated(_:)`.
struct NativeQuoteAddOnDraft: Equatable {
    var label: String
    var description: String?
    var price: Decimal
    var cost: Decimal?

    init(label: String, description: String? = nil, price: Decimal, cost: Decimal? = nil) {
        self.label = label
        self.description = description
        self.price = price
        self.cost = cost
    }
}

/// The quote-options sheet's read model (spec §6.5), projected from one
/// canonical job by `AppStore.quoteOptionsState(jobID:)`.
struct NativeQuoteOptionsState: Equatable {
    struct Tier: Equatable, Identifiable {
        let id: String
        let name: String
        let description: String
        let total: Decimal
        let isRecommended: Bool
        let isAccepted: Bool
    }

    struct AddOn: Equatable, Identifiable {
        let id: String
        let label: String
        let description: String
        let price: Decimal
        let cost: Decimal?
        let isAccepted: Bool
    }

    struct Acceptance: Equatable {
        let tierName: String
        let addOnLabels: [String]
        let total: Decimal
        let acceptedAt: String
        /// The customer chose through the approval link (vs. owner-recorded).
        let viaLink: Bool
    }

    /// Empty for a single-total estimate.
    let tiers: [Tier]
    let addOns: [AddOn]
    let acceptance: Acceptance?
    /// Spec §6.5: start/edit only on a lead or sent estimate still open.
    let isEditable: Bool
    /// M3: accepted, or the customer's approval has landed.
    let isReadOnly: Bool
    /// The calculator's job total (the recommended tier before acceptance).
    let jobTotal: Decimal
    /// Phase 25 review fix: the customer's approval link is still live
    /// (no approval yet) and shows options other than these — options
    /// edited, started or removed since it was sent. The sheet says the link
    /// shows the sent version until the estimate is re-sent; edits stay
    /// allowed, and if the customer approves the sent version the decision
    /// reconciler applies exactly that.
    let linkShowsEarlierVersion: Bool
    /// The customer's approval landed without an option choice (an options
    /// snapshot approved on a page that sends none, spec §10): the job keeps
    /// the recommended option's price and nothing further is applied.
    let approvedWithoutChoice: Bool

    var hasOptions: Bool { !tiers.isEmpty }
    var canDuplicateTier: Bool { isEditable && tiers.count < NativeQuoteOptions.maxTiers }
    var canDeleteTier: Bool { isEditable && tiers.count > NativeQuoteOptions.minTiers }
    var canAddAddOn: Bool { isEditable && addOns.count < NativeQuoteOptions.maxAddOns }
    /// Manual approval needs the owner to pick: a sent estimate with options
    /// and no customer decision yet.
    var needsOwnerChoice: Bool { hasOptions && isEditable }

    init(job: Canonical.Job) {
        let options = job.quoteOptions
        let acceptance = options?.acceptance
        let acceptedAddOns = Set(acceptance?.addOnIds ?? [])
        tiers = (options?.tiers ?? []).map {
            Tier(
                id: $0.id,
                name: $0.name,
                description: $0.description ?? "",
                total: $0.estimateTotal,
                isRecommended: $0.id == options?.recommendedTierId,
                isAccepted: $0.id == acceptance?.tierId
            )
        }
        addOns = (options?.addOns ?? []).map {
            AddOn(
                id: $0.id,
                label: $0.label,
                description: $0.description ?? "",
                price: $0.price,
                cost: $0.cost,
                isAccepted: acceptedAddOns.contains($0.id)
            )
        }
        self.acceptance = acceptance.map { accepted in
            Acceptance(
                // A tier deleted before a link acceptance landed (spec §6.3):
                // the consented price still applies, under the customer's
                // name for it when the approval carries one.
                tierName: options?.tier(id: accepted.tierId)?.name
                    ?? job.approval?.selection?.tierName
                    ?? "Option no longer listed",
                addOnLabels: (options?.acceptedAddOns ?? []).map(\.label),
                total: accepted.total,
                acceptedAt: accepted.acceptedAt,
                viaLink: accepted.source == Canonical.QuoteAcceptance.sourceLink
            )
        }
        isEditable = NativeQuoteOptions.isEditable(job)
        isReadOnly = NativeQuoteOptions.isReadOnly(job)
        jobTotal = job.estimateTotal
        if let approval = job.approval, approval.decision != "approved" {
            do {
                linkShowsEarlierVersion = try CanonicalUIAdapters.estimateApprovalSnapshotOptions(job: job)
                    != approval.snapshot.options
            } catch {
                // A shape the Worker would refuse cannot be what was sent.
                linkShowsEarlierVersion = true
            }
        } else {
            linkShowsEarlierVersion = false
        }
        approvedWithoutChoice = acceptance == nil
            && options != nil
            && job.approval?.decision == "approved"
            && job.approval?.selection == nil
            && job.approval?.snapshot.options != nil
    }
}

/// Pure good/better/best quote-options domain (Roadmap Phase 25, spec §6.2,
/// §6.3 and §6.4). Every function takes and returns `Canonical.Job` values;
/// persistence, sync and UI wiring live in `AppStore`.
///
/// Invariants (spec §2.1):
/// - M1: before acceptance the job's calculator fields and `estimateTotal`
///   equal the recommended tier's.
/// - M2: after acceptance they equal the accepted tier's, and
///   `estimateTotal = acceptance.total` (tier total + accepted add-ons).
/// - M3: `acceptance` is written once; edits are refused once the options are
///   accepted or the approval is approved (`isReadOnly`).
enum NativeQuoteOptions {
    static let minTiers = 2
    static let maxTiers = 3
    static let maxAddOns = 10
    static let tierNameMaxLength = 60
    static let tierDescriptionMaxLength = 300
    static let addOnLabelMaxLength = 80
    static let addOnDescriptionMaxLength = 200
    static let addOnAmountCeiling: Decimal = 1_000_000
    static let defaultTierNames = ["Good", "Better", "Best"]

    static func newTierID() -> String { "qt_\(UUID().uuidString.lowercased())" }
    static func newAddOnID() -> String { "qa_\(UUID().uuidString.lowercased())" }

    // MARK: - State

    /// M3: no option edits once the options are accepted or the customer's
    /// approval has landed (even before the reconciler applies it).
    static func isReadOnly(_ job: Canonical.Job) -> Bool {
        job.quoteOptions?.acceptance != nil || job.approval?.decision == "approved"
    }

    /// Spec §6.5: options are started and edited only while the job is a
    /// lead or a sent estimate and the choice is still open.
    static func isEditable(_ job: Canonical.Job) -> Bool {
        (job.status == "lead" || job.status == "estimate_sent") && !isReadOnly(job)
    }

    /// The cheapest tier total, for "from $X" copy. `nil` without options.
    static func lowestTierTotal(_ job: Canonical.Job) -> Decimal? {
        job.quoteOptions?.tiers.map(\.estimateTotal).min()
    }

    // MARK: - Tier editing

    /// Turns a single-total estimate into options: tier 1 ("Good") is the
    /// job's current pricing and stored total, tier 2 ("Better") a duplicate.
    /// Tier 1 is recommended, so the job's own pricing is unchanged (M1).
    static func startOptions(
        job: Canonical.Job,
        makeTierID: () -> String = newTierID
    ) throws -> Canonical.Job {
        guard job.quoteOptions == nil else { throw NativeQuoteOptionsError.alreadyHasOptions }
        guard !isReadOnly(job) else { throw NativeQuoteOptionsError.readOnly }
        let good = Canonical.QuoteTier(id: makeTierID(), name: defaultTierNames[0], pricingOf: job)
        let better = Canonical.QuoteTier(id: makeTierID(), name: defaultTierNames[1], pricingOf: job)
        var result = job
        result.quoteOptions = Canonical.QuoteOptions(
            tiers: [good, better],
            addOns: [],
            recommendedTierId: good.id
        )
        return result
    }

    /// Appends a copy of one tier's pricing (max 3 tiers). The copy gets the
    /// first unused default name — "Best" for the usual third tier — and no
    /// description. The job's own pricing is unchanged.
    static func duplicateTier(
        job: Canonical.Job,
        tierID: String,
        makeTierID: () -> String = newTierID
    ) throws -> Canonical.Job {
        var options = try editableOptions(job)
        guard let source = options.tier(id: tierID) else { throw NativeQuoteOptionsError.tierNotFound }
        guard options.tiers.count < maxTiers else { throw NativeQuoteOptionsError.tierLimitReached }
        options.tiers.append(Canonical.QuoteTier(
            id: makeTierID(),
            name: defaultDuplicateName(options),
            laborHours: source.laborHours,
            laborBreakdown: source.laborBreakdown,
            laborRate: source.laborRate,
            materials: source.materials,
            materialMarkup: source.materialMarkup,
            jobCosts: source.jobCosts,
            pricingInputs: source.pricingInputs,
            overhead: source.overhead,
            margin: source.margin,
            estimateTotal: source.estimateTotal
        ))
        var result = job
        result.quoteOptions = options
        return result
    }

    /// Deletes a tier while at least two remain. Deleting the recommended
    /// tier recommends the first remaining one and mirrors it (M1).
    static func deleteTier(job: Canonical.Job, tierID: String) throws -> Canonical.Job {
        var options = try editableOptions(job)
        guard let index = options.tiers.firstIndex(where: { $0.id == tierID }) else {
            throw NativeQuoteOptionsError.tierNotFound
        }
        guard options.tiers.count > minTiers else { throw NativeQuoteOptionsError.tierMinimumReached }
        options.tiers.remove(at: index)
        var result = job
        if options.recommendedTierId == tierID, let first = options.tiers.first {
            options.recommendedTierId = first.id
            mirrorUnaccepted(first, into: &result)
        }
        result.quoteOptions = options
        return result
    }

    /// "Remove options": the kept tier's pricing and total become the job's
    /// and `quoteOptions` is cleared, back to a single-total estimate.
    static func removeOptions(job: Canonical.Job, keepingTierID: String) throws -> Canonical.Job {
        let options = try editableOptions(job)
        guard let kept = options.tier(id: keepingTierID) else { throw NativeQuoteOptionsError.tierNotFound }
        var result = job
        mirrorUnaccepted(kept, into: &result)
        result.quoteOptions = nil
        return result
    }

    /// Trims and stores a customer-facing tier name (1–60 characters).
    static func renameTier(job: Canonical.Job, tierID: String, name: String) throws -> Canonical.Job {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...tierNameMaxLength).contains(length(trimmed)) else {
            throw NativeQuoteOptionsError.invalidTierName
        }
        return try updatingTier(job: job, tierID: tierID) { $0.name = trimmed }
    }

    /// Trims and stores a tier description (0–300 characters; blank clears it).
    static func describeTier(
        job: Canonical.Job,
        tierID: String,
        description: String?
    ) throws -> Canonical.Job {
        let trimmed = description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard length(trimmed) <= tierDescriptionMaxLength else {
            throw NativeQuoteOptionsError.tierDescriptionTooLong
        }
        return try updatingTier(job: job, tierID: tierID) { $0.description = trimmed.isEmpty ? nil : trimmed }
    }

    /// Recommends a tier and mirrors its pricing and total into the job (M1).
    static func setRecommendedTier(job: Canonical.Job, tierID: String) throws -> Canonical.Job {
        var options = try editableOptions(job)
        guard let tier = options.tier(id: tierID) else { throw NativeQuoteOptionsError.tierNotFound }
        options.recommendedTierId = tierID
        var result = job
        mirrorUnaccepted(tier, into: &result)
        result.quoteOptions = options
        return result
    }

    /// Saves a calculator draft into one tier — see
    /// `CanonicalUIAdapters.canonical(from:tierID:baseline:)`. Mirrors into
    /// the job only when the tier is recommended (before acceptance) or
    /// accepted (after it).
    static func tierPricingSaved(
        job: Canonical.Job,
        tierID: String,
        draft: NativeJobPricingDraft
    ) throws -> Canonical.Job {
        try CanonicalUIAdapters.canonical(from: draft, tierID: tierID, baseline: job)
    }

    // MARK: - Add-ons

    /// Trims and checks owner input against the §2.1 add-on limits.
    static func validated(_ draft: NativeQuoteAddOnDraft) throws -> NativeQuoteAddOnDraft {
        let label = draft.label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...addOnLabelMaxLength).contains(length(label)) else {
            throw NativeQuoteOptionsError.invalidAddOnLabel
        }
        let description = draft.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard length(description) <= addOnDescriptionMaxLength else {
            throw NativeQuoteOptionsError.addOnDescriptionTooLong
        }
        guard draft.price > 0, draft.price <= addOnAmountCeiling, isWholeCents(draft.price) else {
            throw NativeQuoteOptionsError.invalidAddOnPrice
        }
        if let cost = draft.cost {
            guard cost >= 0, cost <= addOnAmountCeiling, isWholeCents(cost) else {
                throw NativeQuoteOptionsError.invalidAddOnCost
            }
        }
        return NativeQuoteAddOnDraft(
            label: label,
            description: description.isEmpty ? nil : description,
            price: draft.price,
            cost: draft.cost
        )
    }

    /// Appends a validated add-on (max 10). Idempotent per id: the add-on
    /// editor mints its id once per sheet (`NativeQuoteAddOnEditorDraft`), so
    /// a repeated Save — a double tap — finds that id already present and
    /// rewrites the same add-on instead of creating a second one.
    static func addAddOn(
        job: Canonical.Job,
        draft: NativeQuoteAddOnDraft,
        makeAddOnID: () -> String = newAddOnID
    ) throws -> Canonical.Job {
        var options = try editableOptions(job)
        let valid = try validated(draft)
        let id = makeAddOnID()
        if options.addOn(id: id) != nil {
            return try editAddOn(job: job, addOnID: id, draft: valid)
        }
        guard options.addOns.count < maxAddOns else { throw NativeQuoteOptionsError.addOnLimitReached }
        options.addOns.append(Canonical.QuoteAddOn(
            id: id,
            label: valid.label,
            description: valid.description,
            price: valid.price,
            cost: valid.cost
        ))
        var result = job
        result.quoteOptions = options
        return result
    }

    /// Replaces an add-on's owner fields, keeping its id and nested metadata.
    static func editAddOn(
        job: Canonical.Job,
        addOnID: String,
        draft: NativeQuoteAddOnDraft
    ) throws -> Canonical.Job {
        var options = try editableOptions(job)
        guard let index = options.addOns.firstIndex(where: { $0.id == addOnID }) else {
            throw NativeQuoteOptionsError.addOnNotFound
        }
        let valid = try validated(draft)
        options.addOns[index].label = valid.label
        options.addOns[index].description = valid.description
        options.addOns[index].price = valid.price
        options.addOns[index].cost = valid.cost
        var result = job
        result.quoteOptions = options
        return result
    }

    static func deleteAddOn(job: Canonical.Job, addOnID: String) throws -> Canonical.Job {
        var options = try editableOptions(job)
        guard let index = options.addOns.firstIndex(where: { $0.id == addOnID }) else {
            throw NativeQuoteOptionsError.addOnNotFound
        }
        options.addOns.remove(at: index)
        var result = job
        result.quoteOptions = options
        return result
    }

    // MARK: - Snapshot and selection (spec §2.2, §3)

    /// The frozen `snapshot.options` for a job — see
    /// `CanonicalUIAdapters.estimateApprovalSnapshotOptions(job:)`.
    static func snapshotOptions(job: Canonical.Job) throws -> Canonical.EstimateApprovalSnapshot.Options? {
        try CanonicalUIAdapters.estimateApprovalSnapshotOptions(job: job)
    }

    /// §3: `round2(cents(tier.total) + Σ cents(addOn.amount)) / 100`, in
    /// integer cents exactly as the Worker computes it.
    static func selectionTotal(tierTotal: Decimal, addOnAmounts: [Decimal]) -> Decimal {
        FinancialDecimal.integerCentsSum([tierTotal] + addOnAmounts)
    }

    /// §3, the server's `resolveSelection` mirrored for parity: a missing or
    /// unknown tier is `choose_option`; more than ten raw add-on ids (checked
    /// before de-duplication) or any unknown id is `invalid_addons`;
    /// duplicates are dropped and the result follows the snapshot's add-on
    /// order. Lines are the tier's lines then one line per add-on.
    static func resolveSelection(
        snapshotOptions options: Canonical.EstimateApprovalSnapshot.Options,
        tierId: String?,
        addOnIds: [String]
    ) -> Result<Canonical.EstimateSelection, NativeQuoteSelectionError> {
        guard let tierId, let tier = options.tiers.first(where: { $0.id == tierId }) else {
            return .failure(.chooseOption)
        }
        guard addOnIds.count <= maxAddOns else { return .failure(.invalidAddOns) }
        let known = Set(options.addOns.map(\.id))
        guard addOnIds.allSatisfy(known.contains) else { return .failure(.invalidAddOns) }
        let requested = Set(addOnIds)
        let chosen = options.addOns.filter { requested.contains($0.id) }
        let tierLines = tier.lineItems.map {
            Canonical.EstimateApprovalSnapshot.LineItem(label: $0.label, amount: $0.amount)
        }
        let addOnLines = chosen.map {
            Canonical.EstimateApprovalSnapshot.LineItem(label: $0.label, amount: $0.amount)
        }
        return .success(Canonical.EstimateSelection(
            tierId: tier.id,
            tierName: tier.name,
            addOnIds: chosen.map(\.id),
            addOns: chosen.map { .init(id: $0.id, label: $0.label, amount: $0.amount) },
            lineItems: tierLines + addOnLines,
            total: selectionTotal(tierTotal: tier.total, addOnAmounts: chosen.map(\.amount))
        ))
    }

    // MARK: - Acceptance (M2, M3)

    /// Records the accepted choice once (M3: a job that already has an
    /// acceptance is returned unchanged) and applies M2: the accepted tier's
    /// pricing becomes the job's and `estimateTotal = acceptance.total`.
    ///
    /// - `consentedTotal` (a link acceptance passes `approval.selection.total`)
    ///   is the price the customer agreed to and wins over the current tier,
    ///   so a tier edited after sending is absorbed by the residual line. With
    ///   it, an unknown tier keeps the job's pricing as it is and an unknown
    ///   add-on id is still recorded.
    /// - Without it (an owner-recorded choice) the total is the tier total plus
    ///   the add-on prices in integer cents, and the tier and every add-on
    ///   must exist.
    ///
    /// Add-on ids are de-duplicated and put in the job's add-on order (any
    /// unknown ids last, in input order). Status is not changed here.
    static func applyAcceptance(
        job: Canonical.Job,
        tierId: String,
        addOnIds: [String],
        acceptedAt: String,
        source: String,
        consentedTotal: Decimal? = nil
    ) throws -> Canonical.Job {
        guard var options = job.quoteOptions else { throw NativeQuoteOptionsError.noOptions }
        guard options.acceptance == nil else { return job }

        var seen = Set<String>()
        let unique = addOnIds.filter { seen.insert($0).inserted }
        let known = options.addOns.filter { seen.contains($0.id) }
        let knownIDs = Set(known.map(\.id))
        let unknown = unique.filter { !knownIDs.contains($0) }
        let tier = options.tier(id: tierId)

        let total: Decimal
        if let consentedTotal {
            total = consentedTotal
        } else {
            guard let tier else { throw NativeQuoteOptionsError.tierNotFound }
            guard unknown.isEmpty else { throw NativeQuoteOptionsError.addOnNotFound }
            total = FinancialDecimal.integerCentsSum([tier.estimateTotal] + known.map(\.price))
        }

        var result = job
        if let tier { result.applyCalculatorPricing(of: tier) }
        result.estimateTotal = total
        options.acceptance = Canonical.QuoteAcceptance(
            tierId: tierId,
            addOnIds: known.map(\.id) + unknown,
            total: total,
            acceptedAt: acceptedAt,
            source: source
        )
        result.quoteOptions = options
        return result
    }

    // MARK: - Decision reconciler (spec §6.3)

    /// Applies a server-written customer decision to one job, or returns `nil`
    /// when nothing changes (so the caller saves and queues an upsert only for
    /// real changes). Run it on every non-deleted job after each pull.
    ///
    /// - Status moves forward only: from `lead`/`estimate_sent`, approved goes
    ///   to `approved` and declined to `declined`; a `declined` job whose
    ///   same-token approval is now approved (the customer approved after
    ///   declining) moves to `approved`
    ///   (`JobLifecycleRules.statusAfterEstimateDecision`). Any other status,
    ///   including an unknown one, is left alone. Only the job's *current*
    ///   approval counts: a revised declined estimate has none (the old one
    ///   is archived in `approvalHistory`, its link revoked), so a stale
    ///   decision cannot resurrect it.
    /// - On approval, with no acceptance recorded yet, the approved snapshot
    ///   decides the price — whatever the job's options look like now
    ///   (spec §12 "Review fixes (2026-10-03)"):
    ///   - an options snapshot with the server's `selection`: the job's
    ///     options are rebuilt as the customer saw them
    ///     (`optionsAsApproved`) and the selection is applied once as a link
    ///     acceptance with the consented `selection.total` (accepted at
    ///     `consentAt`). This also covers options removed, restarted or
    ///     re-tiered after sending.
    ///   - a single-price snapshot while the job holds never-sent draft
    ///     options: the customer approved that single price, so the drafts
    ///     are dropped and the job's total becomes the snapshot total
    ///     (`applyingSinglePriceApproval`).
    static func reconcileEstimateDecision(job: Canonical.Job) -> Canonical.Job? {
        guard let approval = job.approval, let decisionText = approval.decision else { return nil }
        let decision: EstimateDecision
        switch decisionText {
        case "approved": decision = .approved
        case "declined": decision = .declined
        default: return nil
        }

        var result = job
        var changed = false
        if let status = JobLifecycleStatus(rawValue: job.status) {
            let next = JobLifecycleRules.statusAfterEstimateDecision(status, decision: decision)
            if next != status {
                result.status = next.rawValue
                changed = true
            }
        }
        guard decision == .approved, result.quoteOptions?.acceptance == nil else {
            return changed ? result : nil
        }
        if let selection = approval.selection {
            var base = result
            if let frozen = approval.snapshot.options {
                base.quoteOptions = optionsAsApproved(frozen, job: base)
            }
            if base.quoteOptions != nil,
               let accepted = try? applyAcceptance(
                   job: base,
                   tierId: selection.tierId,
                   addOnIds: selection.addOnIds,
                   // The server stamps consentAt with every decision; sentAt
                   // only guards a malformed record.
                   acceptedAt: approval.consentAt ?? approval.sentAt,
                   source: Canonical.QuoteAcceptance.sourceLink,
                   consentedTotal: selection.total
               ) {
                result = accepted
                changed = true
            }
        } else if approval.snapshot.options == nil, result.quoteOptions != nil {
            result = applyingSinglePriceApproval(result, snapshot: approval.snapshot)
            changed = true
        }
        return changed ? result : nil
    }

    /// The job's quote options exactly as the approved snapshot froze them:
    /// the snapshot's tiers (name, description, total) and add-ons (label,
    /// description, amount as `price`), in its order, with its recommended
    /// tier. Calculator fields and internal add-on `cost` are not in the
    /// snapshot, so they carry over by id from the job's current options;
    /// a tier the job no longer has takes the job's current pricing (the
    /// spec §6.3 missing-tier rule: the pricing stays, the consented total
    /// wins). Tiers and add-ons the customer never saw are dropped; the
    /// options are read-only from here on (M3).
    static func optionsAsApproved(
        _ frozen: Canonical.EstimateApprovalSnapshot.Options,
        job: Canonical.Job
    ) -> Canonical.QuoteOptions {
        let current = job.quoteOptions
        let tiers = frozen.tiers.map { sent -> Canonical.QuoteTier in
            var tier = current?.tier(id: sent.id)
                ?? Canonical.QuoteTier(id: sent.id, name: sent.name, pricingOf: job)
            tier.name = sent.name
            tier.description = sent.description
            tier.estimateTotal = sent.total
            return tier
        }
        let addOns = frozen.addOns.map { sent -> Canonical.QuoteAddOn in
            var addOn = current?.addOn(id: sent.id)
                ?? Canonical.QuoteAddOn(id: sent.id, label: sent.label, price: sent.amount)
            addOn.label = sent.label
            addOn.description = sent.description
            addOn.price = sent.amount
            return addOn
        }
        var options = current
            ?? Canonical.QuoteOptions(tiers: [], addOns: [], recommendedTierId: frozen.recommendedTierId)
        options.tiers = tiers
        options.addOns = addOns
        options.recommendedTierId = frozen.recommendedTierId
        return options
    }

    /// The customer approved a single-price snapshot while the job held
    /// draft options that were never sent. The drafts are dropped (they can
    /// no longer be sent or chosen) and the job's total becomes the approved
    /// snapshot total. When a draft tier still prices exactly what was sent
    /// (same total and customer lines; the recommended tier is tried first),
    /// its calculator fields become the job's; otherwise the job keeps its
    /// current pricing and the invoice bills the approved lines
    /// (`approvedInvoiceQuote`).
    private static func applyingSinglePriceApproval(
        _ job: Canonical.Job,
        snapshot: Canonical.EstimateApprovalSnapshot
    ) -> Canonical.Job {
        var result = job
        let sent = snapshot.lineItems.map { LineKey(label: $0.label, amount: $0.amount) }
        let tiers = job.quoteOptions?.tiers ?? []
        let ordered = tiers.filter { $0.id == job.quoteOptions?.recommendedTierId }
            + tiers.filter { $0.id != job.quoteOptions?.recommendedTierId }
        if let match = ordered.first(where: { tier in
            tier.estimateTotal == snapshot.total
                && CanonicalUIAdapters.estimateLineItems(for: tier).map { LineKey(label: $0.label, amount: $0.amount) } == sent
        }) {
            result.applyCalculatorPricing(of: match)
        }
        result.estimateTotal = snapshot.total
        result.quoteOptions = nil
        return result
    }

    /// A customer line compared by what the customer sees (label and
    /// amount), ignoring preservation metadata.
    private struct LineKey: Equatable {
        let label: String
        let amount: Decimal
    }

    /// Spec §6.3 rebase graft: when a pulled `server` job and a pending
    /// `local` job share the approval token and only the server copy carries a
    /// decision, returns `local` with the server's approval (and its approval
    /// history when longer) so a queued local edit cannot erase a customer's
    /// decision. `nil` when no graft applies. Server-only fields are never
    /// device-authored, so the graft is always safe.
    static func graftingServerDecision(onto local: Canonical.Job, from server: Canonical.Job) -> Canonical.Job? {
        guard local.id == server.id,
              let serverApproval = server.approval,
              serverApproval.decision != nil,
              let localApproval = local.approval,
              localApproval.token == serverApproval.token,
              localApproval.decision == nil
        else { return nil }
        var result = local
        result.approval = serverApproval
        if (server.approvalHistory?.count ?? 0) > (local.approvalHistory?.count ?? 0) {
            result.approvalHistory = server.approvalHistory
        }
        return result
    }

    /// The graft over one pull: every `live` job whose id is in
    /// `pendingJobIDs` (a change still queued) takes the pulled server copy's
    /// decision per `graftingServerDecision(onto:from:)`. Returns the jobs in
    /// live order and the grafted records, which the caller re-queues so the
    /// pending push carries the decision instead of erasing it.
    static func graftingServerDecisions(
        live: [Canonical.Job],
        pulled: [Canonical.Job],
        pendingJobIDs: Set<String>
    ) -> (jobs: [Canonical.Job], grafted: [Canonical.Job]) {
        guard !pendingJobIDs.isEmpty else { return (live, []) }
        let serverByID = Dictionary(pulled.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var grafted: [Canonical.Job] = []
        let jobs = live.map { job -> Canonical.Job in
            guard pendingJobIDs.contains(job.id),
                  let server = serverByID[job.id],
                  let next = graftingServerDecision(onto: job, from: server)
            else { return job }
            grafted.append(next)
            return next
        }
        return (jobs, grafted)
    }

    // MARK: - Consumers (spec §6.4)

    /// One invoice line per accepted add-on, in the job's add-on order. Pass
    /// to `JobInvoiceDomain.computeBillableBreakdown(addOnLines:)`.
    static func invoiceAddOnLines(job: Canonical.Job) -> [JobInvoiceLineDraft] {
        (job.quoteOptions?.acceptedAddOns ?? []).map {
            JobInvoiceLineDraft(description: $0.label, amount: $0.price, category: "other")
        }
    }

    /// Σ the internal `cost` of the accepted add-ons that set one. Already
    /// part of `NativeJobProfitability.input`'s estimated direct cost.
    static func acceptedAddOnCost(job: Canonical.Job) -> Decimal {
        job.quoteOptions?.acceptedAddOnCost ?? 0
    }

    /// Phase 25 review fix: the customer-approved lines an invoice from this
    /// job bills, or `nil` to bill the lines derived from the job's current
    /// pricing (today's path). Pass to
    /// `JobInvoiceDomain.computeBillableBreakdown(approvedQuote:)`.
    ///
    /// Non-nil only while a link approval is still the job's price
    /// (`CanonicalUIAdapters.linkApprovedEstimateLines(job:)`), its lines add
    /// up to that price, and the current pricing no longer derives the same
    /// lines — e.g. a tier edited, deleted or removed after sending, or a
    /// single price approved over never-sent draft options. When nothing
    /// drifted the derived lines are the approved ones, so today's invoice
    /// wording is kept. Owner-recorded choices always bill current pricing.
    ///
    /// Categories: the first approved line is the labor line when it is the
    /// derivation's "Labor (…)" line, a "Materials (…)" line right after it
    /// is materials, the trailing "Overhead & operating costs" line of the
    /// tier is overhead, a line matching a current customer-visible direct
    /// cost's label takes that cost's category, and everything else
    /// (including add-ons) is `other`.
    static func approvedInvoiceQuote(job: Canonical.Job) -> JobInvoiceApprovedQuote? {
        guard let approved = CanonicalUIAdapters.linkApprovedEstimateLines(job: job), !approved.isEmpty else {
            return nil
        }
        let approvedSum = approved.reduce(Decimal.zero) { $0 + $1.amount }
        guard FinancialDecimal.cents(approvedSum) == FinancialDecimal.cents(job.estimateTotal) else { return nil }
        let key = { (line: Canonical.EstimateApprovalSnapshot.LineItem) in LineKey(label: line.label, amount: line.amount) }
        guard CanonicalUIAdapters.currentEstimateLines(job: job).map(key) != approved.map(key) else { return nil }

        let addOnCount = job.quoteOptions == nil ? 0 : (job.approval?.selection?.addOns.count ?? 0)
        let tierCount = max(approved.count - addOnCount, 0)
        let directCostCategories = Dictionary(
            (job.jobCosts ?? []).filter(\.customerVisible).map {
                (CanonicalUIAdapters.estimateDirectCostLabel($0), $0.category)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let lines = approved.enumerated().map { index, line -> JobInvoiceLineDraft in
            let category: String
            if index >= tierCount {
                category = "other"
            } else if index == 0, line.label.hasPrefix("Labor (") {
                category = "labor"
            } else if index == 1, line.label.hasPrefix("Materials ("), approved[0].label.hasPrefix("Labor (") {
                category = "materials"
            } else if index == tierCount - 1, line.label == CanonicalUIAdapters.estimateOverheadLineLabel {
                category = "overhead"
            } else {
                category = directCostCategories[line.label] ?? "other"
            }
            return JobInvoiceLineDraft(description: line.label, amount: line.amount, category: category)
        }
        return JobInvoiceApprovedQuote(lines: lines)
    }

    // MARK: - Private

    private static func editableOptions(_ job: Canonical.Job) throws -> Canonical.QuoteOptions {
        guard let options = job.quoteOptions else { throw NativeQuoteOptionsError.noOptions }
        guard !isReadOnly(job) else { throw NativeQuoteOptionsError.readOnly }
        return options
    }

    private static func updatingTier(
        job: Canonical.Job,
        tierID: String,
        _ change: (inout Canonical.QuoteTier) -> Void
    ) throws -> Canonical.Job {
        var options = try editableOptions(job)
        guard let index = options.tiers.firstIndex(where: { $0.id == tierID }) else {
            throw NativeQuoteOptionsError.tierNotFound
        }
        change(&options.tiers[index])
        var result = job
        result.quoteOptions = options
        return result
    }

    /// M1: the job's calculator fields and total become the tier's.
    private static func mirrorUnaccepted(_ tier: Canonical.QuoteTier, into job: inout Canonical.Job) {
        job.applyCalculatorPricing(of: tier)
        job.estimateTotal = tier.estimateTotal
    }

    private static func defaultDuplicateName(_ options: Canonical.QuoteOptions) -> String {
        let used = Set(options.tiers.map { $0.name.lowercased() })
        let start = min(options.tiers.count, defaultTierNames.count)
        let candidates = Array(defaultTierNames[start...]) + Array(defaultTierNames[..<start])
        return candidates.first { !used.contains($0.lowercased()) } ?? "Option \(options.tiers.count + 1)"
    }

    /// Length as JavaScript's `String.length` (UTF-16 code units), the unit the
    /// Worker's snapshot validation counts, so the device never stores a name
    /// the server would reject.
    private static func length(_ text: String) -> Int { text.utf16.count }

    private static func isWholeCents(_ value: Decimal) -> Bool {
        FinancialDecimal.cents(value) == value
    }
}
