import XCTest
@testable import MatronJournal

/// The `/settings` contract: `GET` → `{notices}`, `PATCH {notices}` →
/// `{notices}`, the `{kind:"control", op:"settings", settings}` live frame,
/// and `true` for anything the journal leaves out.
final class UserSettingsTests: XCTestCase {
    private func makeStubbedAPI(status: Int = 200, body: [String: Any]) -> JournalAPI {
        ItemsStubURLProtocol.status = status
        ItemsStubURLProtocol.body = try! JSONSerialization.data(withJSONObject: body)
        ItemsStubURLProtocol.lastRequest = nil
        ItemsStubURLProtocol.lastBody = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ItemsStubURLProtocol.self]
        return JournalAPI(serverURL: URL(string: "https://chat.example.com")!,
                          urlSession: URLSession(configuration: config), token: "t")
    }

    func testGetDecodesTheSettings() async throws {
        let settings = try await makeStubbedAPI(body: ["notices": false]).userSettings()
        XCTAssertEqual(settings, UserSettings(notices: false))
        let request = try XCTUnwrap(ItemsStubURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.path, "/settings")
    }

    func testPatchSendsNoticesAndDecodesTheAnswer() async throws {
        let settings = try await makeStubbedAPI(body: ["notices": true]).updateUserSettings(notices: true)
        XCTAssertEqual(settings.notices, true)
        let request = try XCTUnwrap(ItemsStubURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "PATCH")
        XCTAssertEqual(request.url?.path, "/settings")
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(ItemsStubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(sent as NSDictionary, ["notices": true] as NSDictionary)
    }

    func testNoticesDefaultsToOn() {
        XCTAssertEqual(UserSettings.decode([String: Any]())?.notices, true, "a missing key reads as the default")
        XCTAssertEqual(UserSettings.decode(["notices": "yes"])?.notices, true, "so does a malformed one")
        XCTAssertEqual(UserSettings.decode(["notices": false])?.notices, false)
        XCTAssertNil(UserSettings.decode(nil))
        XCTAssertNil(UserSettings.decode("notices"))
        XCTAssertEqual(UserSettings.defaults.notices, true)
    }

    /// A journal predating the route: the settings screens hide the switch.
    func testOldJournalIsNotFound() async {
        do {
            _ = try await makeStubbedAPI(status: 404, body: ["error": "not_found"]).userSettings()
            XCTFail("expected notFound")
        } catch {
            XCTAssertEqual(error as? JournalAPIError, .notFound)
        }
    }

    func testDecodesSettingsControlFrame() {
        let frame = ServerFrame.decode(#"{"kind":"control","op":"settings","settings":{"notices":false}}"#)
        guard case .settings(let settings) = frame else {
            return XCTFail("expected a settings frame, got \(String(describing: frame))")
        }
        XCTAssertEqual(settings, UserSettings(notices: false))
        XCTAssertNil(ServerFrame.decode(#"{"kind":"control","op":"settings"}"#), "no settings object: skipped")
    }

    // MARK: display_mode

    func testDisplayModeDecodes() {
        XCTAssertEqual(UserSettings.decode(["display_mode": "quiet"])?.displayMode, .quiet)
        XCTAssertEqual(UserSettings.decode(["display_mode": "standard"])?.displayMode, .standard)
        XCTAssertEqual(UserSettings.decode(["display_mode": "developer"])?.displayMode, .developer)
    }

    /// An older journal sends no `display_mode`: Settings shows no choice
    /// and the apps act as in Quiet.
    func testMissingDisplayModeReadsAsQuiet() {
        let settings = UserSettings.decode(["notices": true])
        XCTAssertNil(settings?.displayMode)
        XCTAssertEqual(settings?.effectiveDisplayMode, .quiet)
        XCTAssertNil(UserSettings.decode(["display_mode": NSNull()])?.displayMode)
        XCTAssertEqual(UserSettings.defaults.effectiveDisplayMode, .quiet)
    }

    func testUnknownDisplayModeReadsAsQuiet() {
        XCTAssertEqual(UserSettings.decode(["display_mode": "verbose"])?.displayMode, .quiet)
        XCTAssertEqual(UserSettings.decode(["display_mode": 2])?.displayMode, .quiet)
        XCTAssertEqual(UserSettings.decode(["display_mode": "Standard"])?.displayMode, .quiet, "values are lower case")
    }

    func testOnlyQuietStartsTheCoordinatorQuiet() {
        XCTAssertTrue(DisplayMode.quiet.coordinatorStartsQuiet)
        XCTAssertFalse(DisplayMode.standard.coordinatorStartsQuiet)
        XCTAssertFalse(DisplayMode.developer.coordinatorStartsQuiet)
        XCTAssertEqual(DisplayMode.allCases, [.quiet, .standard, .developer])
    }

    func testPatchSendsDisplayModeAndDecodesTheAnswer() async throws {
        let settings = try await makeStubbedAPI(body: ["notices": true, "display_mode": "developer"])
            .updateUserSettings(displayMode: .developer)
        XCTAssertEqual(settings.displayMode, .developer)
        let request = try XCTUnwrap(ItemsStubURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "PATCH")
        XCTAssertEqual(request.url?.path, "/settings")
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(ItemsStubURLProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(sent as NSDictionary, ["display_mode": "developer"] as NSDictionary)
    }

    func testSettingsControlFrameCarriesDisplayMode() {
        let frame = ServerFrame.decode(#"{"kind":"control","op":"settings","settings":{"notices":true,"display_mode":"standard"}}"#)
        guard case .settings(let settings) = frame else {
            return XCTFail("expected a settings frame, got \(String(describing: frame))")
        }
        XCTAssertEqual(settings.displayMode, .standard)
    }
}
