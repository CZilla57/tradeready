import SwiftUI

// AI data-sharing consent sheet (App Review 5.1.2(i)). Spec:
// docs/superpowers/specs/2026-10-16-ai-data-sharing-consent-design.md §3.
//
// All copy comes from `NativeAIConsent` so tests pin it. The sheet holds no
// state and emits no analytics: the consent store records the decision and
// emits events. Callers present it with `.sheet`; it cannot be swiped away,
// so the only exits are the two buttons (dismissing counts as "Not now").
// Callers also close it, without a grant, when the owner or conversation
// changes underneath it (spec §7).

struct NativeAIConsentSheet: View {
    static let privacyPolicyURL = URL(string: "https://gettradereadyapp.com/privacy.html")!

    let recipient: NativeAIRecipient
    let feature: NativeAIFeature
    let onAllow: () -> Void
    let onNotNow: () -> Void

    init(
        recipient: NativeAIRecipient,
        feature: NativeAIFeature,
        onAllow: @escaping () -> Void,
        onNotNow: @escaping () -> Void
    ) {
        self.recipient = recipient
        self.feature = feature
        self.onAllow = onAllow
        self.onNotNow = onNotNow
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(NativeAIConsent.title(for: recipient))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(NativeAIConsent.contextLine(feature: feature, recipient: recipient))
                    .font(.body)

                VStack(alignment: .leading, spacing: 8) {
                    Text("What's sent")
                        .font(.subheadline.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    ForEach(NativeAIConsent.whatsSentItems(for: recipient), id: \.self) { item in
                        Label {
                            Text(item).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .font(.subheadline)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Who receives it")
                        .font(.subheadline.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(NativeAIConsent.whoReceives(for: recipient))
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(NativeAIConsent.footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Link("Privacy Policy", destination: Self.privacyPolicyURL)
                    .font(.subheadline)
                    .frame(minHeight: NativeAccessibilityAudit.minimumTouchTarget, alignment: .leading)

                VStack(spacing: 12) {
                    Button(action: onAllow) {
                        Text("Allow")
                            .frame(maxWidth: .infinity, minHeight: NativeAccessibilityAudit.minimumTouchTarget)
                    }
                    .tradeReadyProminentButtonStyle()
                    .accessibilityLabel(NativeAIConsent.allowAccessibilityLabel(for: recipient))

                    Button(action: onNotNow) {
                        Text("Not now")
                            .frame(maxWidth: .infinity, minHeight: NativeAccessibilityAudit.minimumTouchTarget)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding()
        }
        .nativeContentColumn(.scroll)
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled()
    }
}
