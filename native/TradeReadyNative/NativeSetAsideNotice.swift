import SwiftUI

// The cloud records this version of the app could not read
// (`Canonical.NativeSyncCursor.setAside`). Everything else loads; the owner
// sees how many are missing, and Settings › Cloud Sync lists them.

/// The app-wide notice, under the sync banner. Dismissing it lasts until the
/// list changes or the app is opened again.
struct NativeSetAsideNotice: View {
    @EnvironmentObject private var store: AppStore
    @State private var dismissed: [String: [String]] = [:]

    var body: some View {
        if store.setAsideRecords != dismissed, let title = Self.title(store.setAsideRecords) {
            HStack(spacing: 9) {
                Image(systemName: "exclamationmark.icloud.fill")
                    .foregroundStyle(Color.tradeWarningText)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text("Safe in the cloud. Details are in Settings, under Cloud Sync.")
                        .font(.caption)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 4)
                Button { dismissed = store.setAsideRecords } label: {
                    Image(systemName: "xmark")
                        .frame(minWidth: NativeAccessibilityAudit.minimumTouchTarget,
                               minHeight: NativeAccessibilityAudit.minimumTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss notice")
            }
            .nativeContentColumnFrame()
            .padding(.leading, 14)
            .padding(.trailing, 4)
            .background(Color.tradeWarningText.opacity(0.12))
            .overlay(alignment: .bottom) { Divider() }
        }
    }

    /// "1 record couldn't be opened", or nil when there is none.
    static func title(_ records: [String: [String]]) -> String? {
        let count = records.values.reduce(0) { $0 + $1.count }
        guard count > 0 else { return nil }
        return "\(count) record\(count == 1 ? "" : "s") couldn't be opened"
    }
}

/// Settings › Cloud Sync: what was set aside, by type and record id (the only
/// name an unreadable record has; support can find it by that).
struct NativeSetAsideRecordsSection: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        if let title = NativeSetAsideNotice.title(store.setAsideRecords) {
            Section {
                ForEach(store.setAsideRecords.keys.sorted(), id: \.self) { table in
                    ForEach(store.setAsideRecords[table] ?? [], id: \.self) { id in
                        LabeledContent(NativeRejectedChangeDisplay.typeLabel(table: table)) {
                            Text(id).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }
            } header: {
                Text(title)
            } footer: {
                Text("This version of the app can't read these records, so they're missing here or show an older copy. They're safe in the cloud, and changes made to them on this device won't replace them. Update the app first. If they're still listed, send this list to support.")
            }
        }
    }
}
