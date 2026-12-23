import Foundation

/// The notice a bridge files when it had to share a secret as a plain
/// browser link because the account has no approval key: "A secret reached
/// you as a browser link". It carries the label `approval-key-setup`, and
/// the app shows a Set Up Approval Key button on it that opens Settings ▸
/// Approval keys.
///
/// The button only opens this device's own settings, so an item that
/// merely looks like one does no harm. Still, only an open notice an agent
/// filed for this user counts: never one another person shares.
public enum ApprovalKeySetupNotice {
    public static let label = "approval-key-setup"
    public static let buttonTitle = "Set Up Approval Key"

    public static func matches(_ item: TrackerItem) -> Bool {
        item.state == .open
            && item.kind == .notice
            && item.createdBy == .agent
            && item.contributor == nil
            && !item.originConvoID.isEmpty
            && item.labels.contains(label)
    }
}
