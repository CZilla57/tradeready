import SwiftUI

/// The create/requestDeposit/finalize sheet, ported from
/// `CreateInvoiceFromJobScreen.tsx`. Simpler than the estimate-review sheet —
/// no composer hand-off, just a `Form` in the style of `InvoiceEditor`. A
/// deposit is an amount to collect now from the full invoice, and finalizing
/// for less than the job's work asks first. Saving
/// calls `AppStore.commitInvoiceFromJob`, which re-derives line items from the
/// job's current record rather than anything computed here.
struct NativeCreateInvoiceFromJobView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State var draft: NativeInvoiceFromJobDraft
    @State private var confirmingShortfall = false

    private var copy: (title: String, cta: String) {
        switch draft.mode {
        case .create: ("Create Invoice", "Create invoice")
        case .requestDeposit: ("Request Deposit", "Request deposit")
        case .finalize: ("Finalize Invoice", "Finalize invoice")
        }
    }

    private var canSave: Bool {
        !draft.customer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.amount > 0
    }

    private var amount: Binding<Double> {
        Binding(
            get: { NSDecimalNumber(decimal: draft.amount).doubleValue },
            set: { draft.amount = Decimal(string: String($0)) ?? 0 }
        )
    }

    // MARK: Deposit and finalize amounts

    private var jobTotal: Decimal { draft.prefillReferenceAmount }

    private func money(_ value: Decimal) -> String { NSDecimalNumber(decimal: value).doubleValue.currency }

    private var depositNote: String {
        if draft.amount > jobTotal {
            return "That's more than the \(money(jobTotal)) job total, so the invoice will be for \(money(draft.amount))."
        }
        if draft.amount == jobTotal {
            return "This asks for the full job total. Lower it to collect part now. The rest stays owed on the same invoice."
        }
        return "The invoice covers the full \(money(jobTotal)) job. After this deposit, \(money(jobTotal - draft.amount)) is still owed."
    }

    private func finalizeNotice(_ shortfall: Decimal) -> some View {
        let total = jobTotal - draft.referralCreditToApply
        return Section {
            Text(shortfall > 0
                 ? "The work on this job comes to \(money(total)). At this amount, \(money(shortfall)) won't be billed."
                 : "The work on this job comes to \(money(total)). This amount is \(money(-shortfall)) more.")
                .font(.footnote).foregroundStyle(Color.tradeWarningText)
            Button("Use \(money(total))") { draft.amount = total }
        }
    }

    private func save() {
        if store.commitInvoiceFromJob(draft) { dismiss() }
    }

    // MARK: Referral credit (Phase 34, spec 2026-10-03-referral-program-design.md §5.6)

    /// On subtracts the whole owed credit from the amount, off adds it back.
    /// Partial application is not in v1, so a credit that is not smaller than
    /// the invoice cannot be turned on.
    private var referralCreditApplied: Binding<Bool> {
        Binding(
            get: { draft.referralCreditToApply > 0 },
            set: { isOn in
                if isOn, draft.referralCreditToApply == 0, referralCreditFits {
                    draft.referralCreditToApply = draft.referralCreditAvailable
                    draft.amount -= draft.referralCreditAvailable
                } else if !isOn, draft.referralCreditToApply > 0 {
                    draft.amount += draft.referralCreditToApply
                    draft.referralCreditToApply = 0
                }
            }
        )
    }

    private var referralCreditFits: Bool { draft.referralCreditAvailable < draft.amount }

    private var referralCreditSection: some View {
        let credit = NSDecimalNumber(decimal: draft.referralCreditAvailable).doubleValue
        return Section {
            Toggle("Apply \(credit.currency) referral credit", isOn: referralCreditApplied)
                .disabled(draft.referralCreditToApply == 0 && !referralCreditFits)
            if draft.referralCreditToApply == 0, !referralCreditFits {
                Text("This credit is more than the invoice. Apply it to a larger one.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Referral credit")
        } footer: {
            Text("Adds a \u{201C}Referral credit\u{201D} line and lowers this invoice. Nothing is applied unless you turn this on.")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if draft.mode == .create, draft.prefillReferenceAmount > 0 {
                    let prefill = NSDecimalNumber(decimal: draft.prefillReferenceAmount).doubleValue
                    Section {
                        Text("Pre-filled from job estimate (\(prefill.currency)). Review and adjust if needed.")
                            .font(.footnote).foregroundStyle(Color.accentColor)
                    }
                }
                if draft.mode == .finalize, draft.finalizeChangeOrderDelta != 0 {
                    let delta = NSDecimalNumber(decimal: draft.finalizeChangeOrderDelta).doubleValue
                    Section {
                        Text("Amount updated to include approved change orders (\(delta > 0 ? "+" : "")\(delta.currency)). Review and adjust if needed.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if draft.finalizeShortfall != 0 { finalizeNotice(draft.finalizeShortfall) }
                if draft.billedFromTracked {
                    Section {
                        Text("⏱ Billed from tracked time. Amount updated to match hours worked.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("Customer") { TextField("Customer name", text: $draft.customer) }
                Section("Details") {
                    TextField("Invoice number", text: $draft.number)
                    CurrencyField(title: draft.mode == .requestDeposit ? "Deposit to collect now" : "Amount", value: amount)
                    if draft.mode == .requestDeposit, jobTotal > 0 {
                        Text(depositNote).font(.footnote).foregroundStyle(.secondary)
                    }
                    DatePicker("Due", selection: $draft.due, displayedComponents: .date)
                    TextField("Description of work", text: $draft.desc, axis: .vertical)
                }
                Section("Contact") {
                    TextField("Email", text: $draft.email).keyboardType(.emailAddress).textInputAutocapitalization(.never)
                    TextField("Phone", text: $draft.phone).keyboardType(.phonePad)
                }
                if draft.referralCreditAvailable > 0 { referralCreditSection }
            }
            .nativeContentColumn(.list)
            .scrollContentBackground(.hidden).background(Color.tradeCanvas)
            .navigationTitle(copy.title)
            .navigationBarTitleDisplayMode(.inline)
            .nativeKeyboardDoneBar()
            .toolbar {
                DismissableFormToolbar(title: copy.cta) {
                    guard canSave else { return }
                    if draft.finalizeShortfall > 0 { confirmingShortfall = true } else { save() }
                }
            }
            .alert("Bill less than the job total?", isPresented: $confirmingShortfall) {
                Button("Bill \(money(draft.amount))") { save() }
                Button("Keep editing", role: .cancel) {}
            } message: {
                Text("\(money(draft.finalizeShortfall)) of the work on this job won't be billed.")
            }
        }
        .nativeAnalyticsScreen(.createInvoiceFromJob)
    }
}
