import XCTest
import MatronModels
@testable import MatronViewModels

/// The secret entry sheet's model: the request, then one send. No Face ID. The value is a fixed dummy string, never a real secret.
@MainActor
final class SecretEntryModelTests: XCTestCase {
    private let dummy = "dummy-value-not-a-secret"
    private let link = SecretRequestLink(url: URL(string: "https://viewer.example.com/l/AbCdEfGh1234")!)
    private let details = SecretRequestDetails(label: "Deploy key", multiline: true, context: nil, expiresAt: nil, token: "tok")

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

    func testReadsTheRequestWithNoUnlockStep() async {
        let model = SecretEntryModel(link: link, box: Box(details: .success(details)))
        await model.start()
        XCTAssertEqual(model.phase, .ready(details))
        XCTAssertEqual(model.host, "viewer.example.com")
    }

    func testSendsOnceAndWipesTheValue() async {
        let box = Box(details: .success(details))
        let model = SecretEntryModel(link: link, box: box)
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
        let model = SecretEntryModel(link: link, box: box)
        await model.start()
        model.value = dummy
        await model.send()
        XCTAssertEqual(model.phase, .failed(.answered, details: details))
        XCTAssertEqual(model.value, "", "nothing left to send it to")
        XCTAssertFalse(model.canSend)
    }

    func testANetworkFailureKeepsTheValueForAnotherTry() async {
        let box = Box(details: .success(details)); box.submitError = .unreachable
        let model = SecretEntryModel(link: link, box: box)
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
        let model = SecretEntryModel(link: link, box: Box(details: .failure(.answered)))
        await model.start()
        XCTAssertEqual(model.phase, .failed(.answered, details: nil))
        model.value = dummy
        XCTAssertFalse(model.canSend)
    }

    func testClearWipesTheValue() {
        let model = SecretEntryModel(link: link, box: Box(details: .success(details)))
        model.value = dummy
        model.clear()
        XCTAssertEqual(model.value, "")
    }
}
