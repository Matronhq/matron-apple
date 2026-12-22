import SwiftUI
import MatronModels

/// What an integration's feed shows where a chat's composer would be: the
/// feed is the journal's own read-only conversation an integration posts
/// into, so there is no one to write to. The journal refuses a message
/// sent there whatever the client, and this says so before anyone tries.
public struct IntegrationFeedFooter: View {
    /// Opens Settings → Integrations; `nil` hides the button.
    let onOpenSettings: (() -> Void)?

    public init(onOpenSettings: (() -> Void)? = nil) {
        self.onOpenSettings = onOpenSettings
    }

    public static let title = "Integration · posts only"
    public static let detail = "Messages here come from an outside system. Nothing you type here would reach anyone."

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: IntegrationIdentities.symbol)
                .foregroundStyle(.matronSecondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: Self.title).font(.subheadline.weight(.semibold))
                Text(verbatim: Self.detail).font(.caption).foregroundStyle(.matronSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let onOpenSettings {
                Button("Settings", action: onOpenSettings)
                    .font(.subheadline)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.integrationFeedFooter")
    }
}
