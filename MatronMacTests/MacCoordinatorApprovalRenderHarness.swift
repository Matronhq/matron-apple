#if os(macOS) && DEBUG
import AppKit
import SwiftUI
import XCTest
import MatronViewModels
@testable import MatronMac

/// Renders the Coordinator section of Settings on the Mac to PNGs, from
/// made-up answers, for pull requests. Off unless `COORDINATOR_SHOTS` names
/// a folder:
///
///     TEST_RUNNER_COORDINATOR_SHOTS=/tmp/coordinator-shots xcodebuild test \
///       -project Matron.xcodeproj -scheme MatronMac -destination 'platform=macOS' \
///       -only-testing:MatronMacTests/MacCoordinatorApprovalRenderHarness
@MainActor
final class MacCoordinatorApprovalRenderHarness: XCTestCase {
    func test_writeRenders() async throws {
        let path = ProcessInfo.processInfo.environment["COORDINATOR_SHOTS"] ?? ""
        try XCTSkipIf(path.isEmpty, "set COORDINATOR_SHOTS to a folder")
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        for shot in CoordinatorApprovalFixtures.cases {
            let (consent, settings) = await CoordinatorApprovalFixtures.stores(consent: shot.consent,
                                                                               autoApprove: shot.autoApprove,
                transfers: shot.transfers)
            let page = Form {
                Section("Coordinator") {
                    LabeledContent("Conversation", value: "Coordinator")
                    HStack {
                        Button("Change…") {}
                        Button("Clear", role: .destructive) {}
                    }
                    .disabled(shot.locked)
                    CoordinatorApprovalSwitches(consent: consent, userSettings: settings, locked: shot.locked,
                                                    keysUnread: shot.keysUnread)
                    LabeledContent("Routines") { Button("Routines…") {} }
                }
            }
            .formStyle(.grouped)
            .frame(width: 620, height: 400)
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let host = MacSnapshotHost(page, appearance: appearance)
                defer { host.close() }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))
                let suffix = appearance == .darkAqua ? "-dark" : ""
                try XCTUnwrap(host.pngData())
                    .write(to: directory.appendingPathComponent("mac-\(shot.name)\(suffix).png"))
            }
        }
    }
}
#endif
