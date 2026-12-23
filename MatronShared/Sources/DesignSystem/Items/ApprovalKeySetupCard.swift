import SwiftUI

/// The card at the top of For you that invites the user to set up an
/// approval key. Pure: the app's `ApprovalKeyPromptModel` supplies the
/// words and acts on the buttons.
public struct ApprovalKeySetupCard: View {
    let title: String
    let message: String
    let onSetUp: () -> Void
    let onNotNow: () -> Void

    public static let setUpTitle = "Set Up"
    public static let notNowTitle = "Not Now"

    public init(title: String, message: String, onSetUp: @escaping () -> Void, onNotNow: @escaping () -> Void) {
        self.title = title; self.message = message; self.onSetUp = onSetUp; self.onNotNow = onNotNow
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.shield.fill")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.matronSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button(Self.setUpTitle, action: onSetUp)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("approvalKeyPrompt.setUp")
                    Button(Self.notNowTitle, action: onNotNow)
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("approvalKeyPrompt.notNow")
                }
                .padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
        .padding(.horizontal)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approvalKeyPrompt")
    }
}
