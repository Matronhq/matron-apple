#if os(macOS)
import AppKit
import SwiftUI
import XCTest
import MatronDesignSystem
import MatronJournal
import MatronModels
import MatronViewModels
@testable import MatronMac

/// Renders the approval-key screens on the Mac to PNGs, from fixture data,
/// for pull requests. Off unless `APPROVAL_SHOTS` names a folder:
///
///     TEST_RUNNER_APPROVAL_SHOTS=/tmp/approval-shots xcodebuild test \
///       -project Matron.xcodeproj -scheme MatronMac -destination 'platform=macOS' \
///       -only-testing:MatronMacTests/MacApprovalRenderHarness
@MainActor
final class MacApprovalRenderHarness: XCTestCase {
    private var deps: AppDependencies!

    override func tearDown() async throws {
        await deps?.stopMaintenanceForTests()
        deps = nil
        try await super.tearDown()
    }

    private func write<V: View>(_ view: V, _ name: String, to directory: URL, dark: Bool = false) throws {
        for appearance in dark ? [NSAppearance.Name.aqua, .darkAqua] : [.aqua] {
            let host = MacSnapshotHost(view, appearance: appearance)
            defer { host.close() }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
            let suffix = appearance == .darkAqua ? "-dark" : ""
            try XCTUnwrap(host.pngData()).write(to: directory.appendingPathComponent("mac-\(name)\(suffix).png"))
        }
    }

    func test_writeRenders() async throws {
        let path = ProcessInfo.processInfo.environment["APPROVAL_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set APPROVAL_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let method = "Touch ID"
        let size = ApprovalPromptPresenter.sheetSize

        // The confirm sheet, for each kind of approval.
        let confirms: [(String, ApprovalConfirmView.Model)] = [
            ("confirm-tap", ApprovalFixtures.tapModel(method: method)),
            ("confirm-consent", ApprovalFixtures.consentModel(method: method)),
            ("confirm-account", ApprovalFixtures.accountModel(method: method)),
            ("confirm-unlock", ApprovalFixtures.unlockModel(method: method)),
            ("confirm-refused", ApprovalFixtures.errorModel(method: method)),
        ]
        for (name, model) in confirms {
            try write(ApprovalConfirmView(model: model, onConfirm: {}, onCancel: {})
                .frame(width: size.width, height: size.height), name, to: directory, dark: name == "confirm-tap")
        }

        // Settings ▸ Approval keys, in each state.
        let scenes: [(String, ApprovalFixtures.Scene)] = [
            ("keys-not-set-up", .notSetUp), ("keys-ready", .ready), ("keys-waiting", .waiting), ("keys-reattach", .needsAttach),
            ("keys-passkeys", .passkeys),
        ]
        for (name, scene) in scenes {
            let model = await ApprovalFixtures.screenModel(scene, thisDevice: "alice's Mac Studio", method: method)
            let height: CGFloat = scene == .passkeys ? 1420 : scene == .ready ? 760 : 520
            try write(ApprovalKeysScreen(model: model).frame(width: 560, height: height),
                      name, to: directory, dark: scene == .ready || scene == .passkeys)
            if scene == .passkeys {
                for (sheetName, confirm) in await ApprovalFixtures.passkeyConfirmModels(model) {
                    try write(ApprovalConfirmView(model: confirm, onConfirm: {}, onCancel: {})
                        .frame(width: size.width, height: size.height), sheetName, to: directory)
                }
            }
        }
        let setUp = await ApprovalFixtures.screenModel(.notSetUp, thisDevice: "alice's Mac Studio", method: method)
        try write(ApprovalKeyPasswordForm(model: setUp, form: .setUp), "keys-set-up-form", to: directory)

        // Boxes: locked, unlocked for a while, and in lockdown.
        deps = AppDependencies()
        let session = UserSession(userID: "alice", deviceID: "3", homeserverURL: URL(string: "https://journal.example")!,
                                  accessToken: "t")
        let boxes = await ApprovalFixtures.boxesViewModel()
        try write(MacBoxesPage(deps: deps, session: session, viewModel: boxes, onOpenConversation: { _ in })
            .frame(width: 1180, height: 560), "boxes-locked", to: directory)
        let locked = try XCTUnwrap(boxes.rows().first { $0.device.name == "box-a" })
        try write(BoxUnlockSheet(device: locked.device, viewModel: boxes, close: {}), "box-unlock", to: directory)

        // The locked-account banner: all a locked device showed before it
        // could unlock.
        try write(AccountLockedBanner().frame(width: 900), "account-locked", to: directory)

        // A device the lock froze: the locked screen, the confirm sheet,
        // and a refused try.
        try write(AccountLockedScreen(since: ApprovalFixtures.lockedSince, method: method, isUnlocking: false,
                                      error: nil, onUnlock: {}, onSignOut: {})
            .frame(width: 900, height: 620), "account-locked-unlock", to: directory, dark: true)
        try write(ApprovalConfirmView(model: ApprovalFixtures.clearPanicModel(method: method), onConfirm: {}, onCancel: {})
            .frame(width: size.width, height: size.height), "confirm-clear-panic", to: directory)
        try write(AccountLockedScreen(since: ApprovalFixtures.lockedSince, method: method, isUnlocking: false,
                                      error: JournalAPIError.approvalInvalidText("mismatch"), onUnlock: {}, onSignOut: {})
            .frame(width: 900, height: 620), "account-locked-unlock-error", to: directory)
    }
}

#endif
