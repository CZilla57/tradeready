import SwiftUI

/// Maintenance-plan (recurring invoice) manager
/// (`screens/RecurringInvoicesScreen.tsx` +
/// `screens/AddRecurringInvoiceScreen.tsx` parity). Generation itself runs on
/// foreground after sync; this screen manages rules. Invoices a plan already
/// generated are real receivables and are never touched by rule edits.
struct NativeRecurringInvoicesView: View {
    @EnvironmentObject private var store: AppStore
    @State private var editorTarget: PlanEditorTarget?
    /// Final review I1: the plan actions dialog and its destructive
    /// confirmation. The confirmation's target is held apart from the
    /// dialog's plan, which SwiftUI clears as the dialog dismisses.
    @State private var planActions = NativeRecurringPlanActionState<Canonical.RecurringInvoice>()
    @State private var saveError: String?
    /// Phase 24: a failed "Remove saved card", shown as a text alert.
    @State private var removeCardError: String?

    /// The open plan editor. One `sheet(item:)` carries the plan with the
    /// presentation (Task 11.11 fix round 1): the old `sheet(isPresented:)`
    /// read a separate `editingRule`, which the "+" action (or ⌘N under the
    /// sheet) set to nil, turning an open edit into a create on Save.
    private enum PlanEditorTarget: Identifiable {
        case new
        case edit(Canonical.RecurringInvoice)

        var id: String {
            switch self {
            case .new: "new"
            case .edit(let rule): "edit-\(rule.id)"
            }
        }

        var rule: Canonical.RecurringInvoice? {
            if case .edit(let rule) = self { rule } else { nil }
        }
    }

    /// Task 11.11 fix round 1: anything this screen presents over itself.
    private var isPresentingAnything: Bool {
        editorTarget != nil || planActions.isPresentingAnything || removeCardError != nil
    }

    /// Phase 24: the status-read failure only matters once autopay is in use.
    private var showsAutopayStatusError: Bool {
        store.autopayStatusError != nil
            && (store.recurringInvoiceRules.contains { $0.autopayEnabled == true }
                || !(store.autopayStatus?.enrollments.isEmpty ?? true))
    }

    /// ⌘N (new plan) never fires under the editor, the plan actions or their alerts.
    private var newShortcut: KeyboardShortcut? {
        isPresentingAnything ? nil : KeyboardShortcut("n", modifiers: .command)
    }

    private static let cadenceLabels: [(RecurrenceCadence, String)] = [
        (.daily, "Daily"), (.weekly, "Weekly"), (.monthly, "Monthly"),
        (.quarterly, "Quarterly"), (.annually, "Annually"),
    ]

    /// The plans list, split out of `body` so the type checker finishes in time
    /// (Phase 24 added a header, footer and autopay line here).
    private var plansSection: some View {
        Section {
            if store.recurringInvoiceRules.isEmpty {
                Text("No maintenance plans yet.").foregroundStyle(.secondary)
            }
            ForEach(store.recurringInvoiceRules, id: \.id) { rule in
                Button { planActions.showActions(for: rule) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(rule.customerName).font(.headline)
                            Text("\(cadenceLabel(rule.cadence)) · \(rule.amount.currency) · \(endText(rule))")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Text("\(rule.occurrenceCount) generated · Next \(rule.nextDueDate)")
                                .font(.caption).foregroundStyle(.secondary)
                            autopayLine(for: rule)
                        }
                        Spacer()
                        Text(rule.isActive ? "Active" : "Paused")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(rule.isActive ? Color.tradeSuccessText : Color.tradeWarningText)
                    }
                }.buttonStyle(.plain)
            }
        } header: {
            Text("Plans")
        } footer: {
            if showsAutopayStatusError, let error = store.autopayStatusError {
                Text(error)
            }
        }
    }

    var body: some View {
        List {
            Section {
                Toggle("Automatic email", isOn: Binding(
                    get: { store.settings.autoSendRecurringInvoicesEnabled },
                    set: { store.settings.autoSendRecurringInvoicesEnabled = $0 }))
                Text("When on, newly generated plan invoices can be emailed automatically. Each plan still opts in individually, and only the newest invoice ever sends.")
                    .font(.caption).foregroundStyle(.secondary)
                // P12-008 review (fix round 1, R41): a setting that was not
                // saved says so; the toggle shows the saved value.
                if let failure = store.settingsSaveFailure {
                    Text(failure).font(.caption).foregroundStyle(Color.tradeDangerText)
                }
            } footer: {
                Text("Turning this on never emails pre-existing invoices.")
            }
            if let saveError {
                Section { Text(saveError).foregroundStyle(Color.tradeDangerText) }
            }
            plansSection
        }
        .nativeContentColumn(.list)
        .tradeReadyListStyle()
        .navigationTitle("Maintenance plans")
        // Phase 24 §6.3: opening the plans list always rereads autopay status.
        .task { await store.refreshAutopayStatus(trigger: .plansList) }
        .toolbar {
            Button {
                guard !isPresentingAnything else { return }
                editorTarget = .new
            } label: { Label(NativeAccessibilityAudit.Label.addMaintenancePlan, systemImage: "plus") }
                .labelStyle(.iconOnly)
                .accessibilityLabel(NativeAccessibilityAudit.Label.addMaintenancePlan)
                .keyboardShortcut(newShortcut)
        }
        .sheet(item: $editorTarget) { target in
            NativeRecurringInvoiceEditor(rule: target.rule)
        }
        .confirmationDialog(
            planActions.actionRule?.customerName ?? "Plan",
            isPresented: Binding(get: { planActions.isDialogPresented }, set: { if !$0 { planActions.dismissActions() } }),
            titleVisibility: .visible,
            presenting: planActions.actionRule
        ) { rule in
            Button(rule.isActive ? "Pause plan" : "Resume plan") {
                if !store.setRecurringInvoiceActive(id: rule.id, isActive: !rule.isActive) {
                    saveError = "The plan could not be updated. Nothing was changed."
                }
                planActions.dismissActions()
            }
            Button("Edit plan") {
                editorTarget = .edit(rule)
                planActions.dismissActions()
            }
            Button("Cancel plan", role: .destructive) {
                planActions.requestDestructive(.cancelPlan, for: rule)
            }
            Button("Delete plan", role: .destructive) {
                planActions.requestDestructive(.deletePlan, for: rule)
            }
            // Phase 24 §6.3: only while a card is on file and not already
            // being removed.
            if let enrollment = store.autopayActiveEnrollment(planID: rule.id),
               !store.autopayRemovalsInFlight.contains(enrollment.id) {
                Button("Remove saved card", role: .destructive) {
                    planActions.requestDestructive(.removeSavedCard, for: rule)
                }
            }
            Button("Dismiss", role: .cancel) { planActions.dismissActions() }
        }
        .alert(
            "Cancel maintenance plan?",
            isPresented: Binding(
                get: { planActions.isConfirming(.cancelPlan) },
                set: { if !$0 { planActions.endConfirmation() } }
            ),
            presenting: planActions.pendingDestructive
        ) { target in
            Button("Cancel plan", role: .destructive) {
                if !store.setRecurringInvoiceActive(id: target.rule.id, isActive: false) {
                    saveError = "The plan could not be paused. Nothing was changed."
                }
                planActions.endConfirmation()
            }
            Button("Keep plan", role: .cancel) { planActions.endConfirmation() }
        } message: { _ in
            Text("No more invoices will be generated. The plan stays in your list, paused. Invoices already created are not affected.")
        }
        .alert(
            "Delete maintenance plan?",
            isPresented: Binding(
                get: { planActions.isConfirming(.deletePlan) },
                set: { if !$0 { planActions.endConfirmation() } }
            ),
            presenting: planActions.pendingDestructive
        ) { target in
            Button("Delete", role: .destructive) {
                if !store.deleteRecurringInvoice(id: target.rule.id) {
                    saveError = "The plan could not be deleted. Nothing was changed."
                }
                planActions.endConfirmation()
            }
            Button("Keep plan", role: .cancel) { planActions.endConfirmation() }
        } message: { target in
            // Phase 24: the Worker removes a deleted plan's saved card.
            Text("This removes the plan permanently. Invoices it already generated are not affected."
                 + (store.autopayActiveEnrollment(planID: target.rule.id) != nil ? " Its saved card is removed too." : ""))
        }
        .alert(
            NativeAutopay.removeTitle,
            isPresented: Binding(
                get: { planActions.isConfirming(.removeSavedCard) },
                set: { if !$0 { planActions.endConfirmation() } }
            ),
            presenting: planActions.pendingDestructive
        ) { target in
            Button("Remove card", role: .destructive) {
                removeSavedCard(for: target.rule)
                planActions.endConfirmation()
            }
            Button("Keep card", role: .cancel) { planActions.endConfirmation() }
        } message: { target in
            Text(NativeAutopay.removeMessage(
                card: store.autopayActiveEnrollment(planID: target.rule.id)?.card,
                customerName: target.rule.customerName))
        }
        .alert(
            NativeAutopay.removeFailedTitle,
            isPresented: Binding(get: { removeCardError != nil }, set: { if !$0 { removeCardError = nil } })
        ) {
            Button("OK", role: .cancel) { removeCardError = nil }
        } message: {
            Text(removeCardError ?? "")
        }
        .nativeAnalyticsScreen(.recurringInvoices)
    }

    /// Phase 24 §6.3: the row's autopay line ("Autopay on · Visa •••• 4242",
    /// "Autopay offered", "Autopay failed Nov 1: card declined"). The words
    /// carry the meaning; the warning color only repeats it.
    @ViewBuilder
    private func autopayLine(for rule: Canonical.RecurringInvoice) -> some View {
        let status = store.autopayPlanStatus(planID: rule.id)
        if let enrollment = store.autopayActiveEnrollment(planID: rule.id),
           store.autopayRemovalsInFlight.contains(enrollment.id) {
            Text("Removing saved card…").font(.caption).foregroundStyle(.secondary)
        } else if let line = NativeAutopay.planRowText(status) {
            Text(line)
                .font(.caption)
                .foregroundStyle(NativeAutopay.planRowIsProblem(status) ? Color.tradeWarningText : Color.secondary)
                .accessibilityLabel(NativeAutopay.planRowAccessibilityText(status) ?? line)
        }
    }

    /// Runs the confirmed remove. The store refuses a second request for the
    /// same card while one is in flight; a failure comes back as an alert.
    private func removeSavedCard(for rule: Canonical.RecurringInvoice) {
        guard let enrollment = store.autopayActiveEnrollment(planID: rule.id) else {
            removeCardError = "This card is no longer on file."
            return
        }
        Task {
            if case .failed(let message) = await store.removeAutopayCard(enrollmentID: enrollment.id) {
                removeCardError = message
            }
        }
    }

    private func cadenceLabel(_ raw: String) -> String {
        Self.cadenceLabels.first(where: { $0.0.rawValue == raw })?.1 ?? raw
    }

    private func endText(_ rule: Canonical.RecurringInvoice) -> String {
        switch rule.endCondition {
        case "count": "Ends after \(rule.endCount ?? 0) invoices"
        case "date": "Ends \(rule.endDate ?? "")"
        default: "No end date"
        }
    }
}

private struct NativeRecurringInvoiceEditor: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let rule: Canonical.RecurringInvoice?

    @State private var customerId = ""
    @State private var customerName = ""
    @State private var description = ""
    @State private var amount = ""
    @State private var dueDays = "30"
    @State private var cadence = RecurrenceCadence.monthly
    @State private var startDate = Date.now
    @State private var endCondition = RecurrenceEndCondition.never
    @State private var endCount = ""
    @State private var endDate = Date.now
    @State private var autoSend = false
    @State private var confirmingAutoSend = false
    /// Phase 24 §6.2: "Offer autopay" and its two confirmations.
    @State private var autopay = false
    @State private var autopayConfirmation: AutopayConfirmation?
    @State private var saveError: String?

    private enum AutopayConfirmation: Identifiable {
        case turnOn, turnOff
        var id: Self { self }
    }

    private var isEditing: Bool { rule != nil }

    private var autopayAvailability: NativeAutopayOfferAvailability {
        NativeAutopay.offerAvailability(
            paymentProvider: store.settings.paymentProvider,
            stripeConnected: store.stripeConnectStatus?.connected,
            stripeDetailsSubmitted: store.stripeConnectStatus?.detailsSubmitted,
            stripeStatusLoading: store.stripeConnectLoading)
    }

    /// Warnings for an edit that changes what a saved card covers.
    private var autopayEditNotes: [String] {
        guard let rule else { return [] }
        return NativeAutopay.editNotes(
            active: store.autopayActiveEnrollment(planID: rule.id),
            newAmount: Double(amount).map { Decimal($0) },
            newCustomerID: customerId)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let saveError {
                    Section { Text(saveError).foregroundStyle(Color.tradeDangerText) }
                }
                Section("Customer") {
                    Picker("Customer", selection: $customerId) {
                        Text("Choose a customer").tag("")
                        ForEach(store.customers) { Text($0.name).tag($0.id) }
                    }
                    .onChange(of: customerId) { _, id in
                        if let c = store.customers.first(where: { $0.id == id }) {
                            customerName = c.name
                        }
                    }
                    if customerId.isEmpty {
                        TextField("Customer name", text: $customerName)
                    }
                }
                Section("Plan") {
                    TextField("Description", text: $description)
                    CurrencyField(title: "Amount per invoice", value: amountBinding)
                    HStack {
                        TextField("Due (days)", text: $dueDays).keyboardType(.numberPad)
                        Picker("Repeats", selection: $cadence) {
                            ForEach(RecurrenceCadence.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                        }
                    }
                    if !isEditing {
                        DatePicker("Starts", selection: $startDate, displayedComponents: .date)
                    }
                }
                Section("Ends") {
                    Picker("End", selection: $endCondition) {
                        Text("Never").tag(RecurrenceEndCondition.never)
                        Text("After a count").tag(RecurrenceEndCondition.count)
                        Text("On a date").tag(RecurrenceEndCondition.date)
                    }.pickerStyle(.segmented)
                    if endCondition == .count {
                        TextField("Number of invoices", text: $endCount).keyboardType(.numberPad)
                    } else if endCondition == .date {
                        DatePicker("End date", selection: $endDate, displayedComponents: .date)
                    }
                }
                Section("Delivery") {
                    Toggle("Email invoices automatically", isOn: Binding(
                        get: { autoSend },
                        set: { value in
                            if value && !autoSend { confirmingAutoSend = true } else { autoSend = value }
                        }))
                    Text("Only the newest generated invoice ever sends, and only when automatic email is also on. Enabling this never emails pre-existing invoices.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Payment") {
                    Toggle("Offer autopay", isOn: Binding(
                        get: { autopay },
                        set: { value in
                            guard value != autopay else { return }
                            if value {
                                autopayConfirmation = .turnOn
                            } else if rule?.autopayEnabled == true {
                                autopayConfirmation = .turnOff
                            } else {
                                autopay = false
                            }
                        }))
                    // Turning it on needs Stripe; turning it off never does.
                    .disabled(!autopay && autopayAvailability != .available)
                    .confirmationDialog(
                        autopayConfirmation == .turnOff ? NativeAutopay.turnOffTitle : NativeAutopay.turnOnTitle,
                        isPresented: Binding(
                            get: { autopayConfirmation != nil },
                            set: { if !$0 { autopayConfirmation = nil } }),
                        titleVisibility: .visible,
                        presenting: autopayConfirmation
                    ) { kind in
                        switch kind {
                        case .turnOn:
                            Button("Offer autopay") { autopay = true }
                            Button("Keep off", role: .cancel) {}
                        case .turnOff:
                            Button("Turn off autopay", role: .destructive) { autopay = false }
                            Button("Keep on", role: .cancel) {}
                        }
                    } message: { kind in
                        Text(kind == .turnOn ? NativeAutopay.turnOnMessage : NativeAutopay.turnOffMessage)
                    }
                    if !autopay, let caption = NativeAutopay.offerCaption(autopayAvailability) {
                        Text(caption).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(NativeAutopay.offerExplanation).font(.caption).foregroundStyle(.secondary)
                    ForEach(autopayEditNotes, id: \.self) { note in
                        Text(note).font(.caption).foregroundStyle(Color.tradeWarningText)
                    }
                }
            }
            .nativeContentColumn(.list)
            .scrollContentBackground(.hidden).background(Color.tradeCanvas)
            .navigationTitle(isEditing ? "Edit plan" : "New plan")
            .navigationBarTitleDisplayMode(.inline)
            .nativeKeyboardDoneBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.keyboardShortcut("s", modifiers: .command) }
            }
            .onAppear(perform: hydrate)
            // Phase 24: the Payment section needs the Stripe connection.
            .task {
                if store.settings.paymentProvider == "stripe", store.stripeConnectStatus == nil {
                    await store.refreshStripeStatus()
                }
            }
            .confirmationDialog("Email invoices automatically?", isPresented: $confirmingAutoSend, titleVisibility: .visible) {
                Button("Enable auto-email") { autoSend = true }
                Button("Keep off", role: .cancel) {}
            } message: {
                Text("New invoices from this plan can be emailed automatically once generated. Invoices it already created are never emailed retroactively.")
            }
        }
        .nativeAnalyticsScreen(.recurringInvoiceEditor)
    }

    private var amountBinding: Binding<Double> {
        Binding(
            get: { Double(amount) ?? 0 },
            set: { amount = $0 == 0 ? "" : String($0) })
    }

    /// A stored YYYY-MM-DD as the start of that local day.
    private static func date(from value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: value)
    }

    private func hydrate() {
        guard let rule else { return }
        customerId = rule.customerId
        customerName = rule.customerName
        description = rule.description
        amount = String(describing: rule.amount)
        dueDays = String(rule.dueDays)
        cadence = RecurrenceCadence(rawValue: rule.cadence) ?? .monthly
        endCondition = RecurrenceEndCondition(rawValue: rule.endCondition) ?? .never
        endCount = rule.endCount.map(String.init) ?? ""
        if let stored = rule.endDate, let date = Self.date(from: stored) { endDate = date }
        autoSend = rule.autoSendEnabled ?? false
        autopay = rule.autopayEnabled ?? false
    }

    private func save() {
        let name = customerName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { saveError = "Choose or enter a customer."; return }
        guard let parsedAmount = Double(amount), parsedAmount > 0 else {
            saveError = "Enter an amount greater than zero."; return
        }
        guard let parsedDueDays = Int(dueDays.trimmingCharacters(in: .whitespacesAndNewlines)),
              parsedDueDays >= 0
        else { saveError = "Due days must be zero or more."; return }
        if endCondition == .count {
            guard let count = Int(endCount.trimmingCharacters(in: .whitespacesAndNewlines)), count >= 1 else {
                saveError = "Enter how many invoices the plan should generate."; return
            }
        }
        // Phase 24 §2.2: autopay binds a card to a customer on file, so a
        // typed-in name can't offer it.
        if autopay && customerId.isEmpty {
            saveError = "Offer autopay needs a customer chosen from your list."
            return
        }
        if autoSend {
            let email = store.customers.first(where: { $0.id == customerId })?.email ?? ""
            if !NativeRecurringInvoices.isPlausibleEmail(email.isEmpty ? nil : email) {
                saveError = "Automatic email needs a valid customer email on file."
                return
            }
        }
        let start = NativeRecurringJobs.todayString(from: startDate)
        if isEditing, let rule {
            let updated = Canonical.RecurringInvoice(
                id: rule.id, customerId: customerId, customerName: name,
                description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                amount: Decimal(parsedAmount), dueDays: parsedDueDays,
                cadence: cadence.rawValue, endCondition: endCondition.rawValue,
                endCount: endCondition == .count ? Int(endCount) : rule.endCount,
                endDate: endCondition == .date ? NativeRecurringJobs.todayString(from: endDate) : rule.endDate,
                occurrenceCount: rule.occurrenceCount, lastGeneratedDate: rule.lastGeneratedDate,
                nextDueDate: rule.nextDueDate, isActive: rule.isActive,
                createdAt: rule.createdAt, autoSendEnabled: autoSend,
                autopayEnabled: autopay ? true : (rule.autopayEnabled == nil ? nil : false),
                preservation: rule.preservation)
            if store.updateRecurringInvoice(updated) { dismiss() }
            else { saveError = "The plan could not be saved. Nothing was changed." }
        } else {
            let created = Canonical.RecurringInvoice(
                id: "rinv_\(Int(Date.now.timeIntervalSince1970 * 1000))",
                customerId: customerId, customerName: name,
                description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                amount: Decimal(parsedAmount), dueDays: parsedDueDays,
                cadence: cadence.rawValue, endCondition: endCondition.rawValue,
                endCount: endCondition == .count ? Int(endCount) : nil,
                endDate: endCondition == .date ? NativeRecurringJobs.todayString(from: endDate) : nil,
                occurrenceCount: 0, lastGeneratedDate: nil, nextDueDate: start,
                isActive: true, createdAt: start, autoSendEnabled: autoSend,
                autopayEnabled: autopay ? true : nil)
            if store.createRecurringInvoice(created) { dismiss() }
            else { saveError = "The plan could not be saved. Nothing was changed." }
        }
    }
}

private extension Decimal {
    var currency: String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        return formatter.string(from: NSDecimalNumber(decimal: self)) ?? "\(self)"
    }
}
