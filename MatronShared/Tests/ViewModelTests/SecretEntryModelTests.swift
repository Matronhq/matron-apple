import XCTest
import MatronAuth
import MatronModels
@testable import MatronViewModels

/// The secret entry sheet's model: Face ID first, then the request, then
/// one send. The value is a fixed dummy string, never a real secret.
@MainActor
final class SecretEntryModelTests: XCTestCase {
    private let dummy = "dummy-value-not-a-secret"
    private let link = SecretRequestLink(url: URL(string: "https://viewer.example.com/l/AbCdEfGh1234")!)
    private let details = SecretRequestDetails(label: "Deploy key", multiline: true, context: nil, expiresAt: nil, token: "tok")

    private final class Auth: BiometricAuthenticating, @unchecked Sendable {
        var method: String? = "Face ID"
        var unlocks = true
        var calls = 0
        func availableMethodName() -> String? { method }
        func authenticate(reason: String) async throws -> Bool { calls += 1; return unlocks }
    }

    private final class Box: SecretRequestBox, @unchecked Sendable {
        var detailsResult: Result<SecretRequestDetails, SecretRequestError>
        var submitError: SecretRequestError?
        var submitted: [String] = []
        init(details: Result<SecretRequestDetails, SecretRequestError>) { detailsResult = details }
        func details(for link: SecretRequestLink) async throws -> SecretRequestDetails { try detailsResult.get() }
        func submit(_ value: String, details: SecretRequestDetails, to link: SecretRequestLink) async throws {
            if let submitError { throw submitError }
            submitted.append(value)
        }
    }

    func testUnlocksThenReadsTheRequest() async {
        let auth = Auth(); let box = Box(details: .success(details))
        let model = SecretEntryModel(link: link, box: box, auth: auth)
        await model.start()
        XCTAssertEqual(auth.calls, 1)
        XCTAssertEqual(model.phase, .ready(details))
        XCTAssertEqual(model.host, "viewer.example.com")
    }

    func testACancelledFaceIDReadsNothing() async {
        let auth = Auth(); auth.unlocks = false
        let model = SecretEntryModel(link: link, box: Box(details: .success(details)), auth: auth)
        await model.start()
        XCTAssertEqual(model.phase, .locked)
    }

    func testADeviceWithNoWayToUnlockGoesStraightOn() async {
        let auth = Auth(); auth.method = nil
        let model = SecretEntryModel(link: link, box: Box(details: .success(details)), auth: auth)
        await model.start()
        XCTAssertEqual(auth.calls, 0)
        XCTAssertEqual(model.phase, .ready(details))
    }

    func testSendsOnceAndWipesTheValue() async {
        let box = Box(details: .success(details))
        let model = SecretEntryModel(link: link, box: box, auth: Auth())
        await model.start()
        XCTAssertFalse(model.canSend, "nothing typed")
        model.value = dummy
        XCTAssertTrue(model.canSend)
        await model.send()
        XCTAssertEqual(box.submitted, [dummy])
        XCTAssertEqual(model.phase, .sent(label: "Deploy key"))
        XCTAssertEqual(model.value, "")
        XCTAssertFalse(model.canSend)
        await model.send()
        XCTAssertEqual(box.submitted.count, 1, "a sent request is not sent again")
    }

    func testAnotherDeviceGotThereFirst() async {
        let box = Box(details: .success(details)); box.submitError = .answered
        let model = SecretEntryModel(link: link, box: box, auth: Auth())
        await model.start()
        model.value = dummy
        await model.send()
        XCTAssertEqual(model.phase, .failed(.answered, details: details))
        XCTAssertEqual(model.value, "", "nothing left to send it to")
        XCTAssertFalse(model.canSend)
    }

    func testANetworkFailureKeepsTheValueForAnotherTry() async {
        let box = Box(details: .success(details)); box.submitError = .unreachable
        let model = SecretEntryModel(link: link, box: box, auth: Auth())
        await model.start()
        model.value = dummy
        await model.send()
        XCTAssertEqual(model.phase, .failed(.unreachable, details: details))
        XCTAssertEqual(model.value, dummy)
        XCTAssertTrue(model.canSend)
        box.submitError = nil
        await model.send()
        XCTAssertEqual(box.submitted, [dummy])
        XCTAssertEqual(model.phase, .sent(label: "Deploy key"))
    }

    func testAnAnsweredRequestIsSaidBeforeTyping() async {
        let model = SecretEntryModel(link: link, box: Box(details: .failure(.answered)), auth: Auth())
        await model.start()
        XCTAssertEqual(model.phase, .failed(.answered, details: nil))
        model.value = dummy
        XCTAssertFalse(model.canSend)
    }

    func testClearWipesTheValue() {
        let model = SecretEntryModel(link: link, box: Box(details: .success(details)), auth: Auth())
        model.value = dummy
        model.clear()
        XCTAssertEqual(model.value, "")
    }
}
