import Foundation
import Observation
import MatronAuth
import MatronJournal
import MatronModels

/// Reads a secret request from the box that asked and posts the value
/// back. Behind a seam so tests run without a network.
public protocol SecretRequestBox: Sendable {
    func details(for link: SecretRequestLink) async throws -> SecretRequestDetails
    func submit(_ value: String, details: SecretRequestDetails, to link: SecretRequestLink) async throws
}

/// Drives the secret entry sheet: Face ID first, then the request from the
/// box, then the value, posted straight back to the box.
///
/// The value lives in `value` while the sheet is open and nowhere else. It
/// is never logged, saved as a draft or put in the journal, and `clear()`
/// wipes it when the sheet closes or the app goes to the background.
@MainActor @Observable
public final class SecretEntryModel: Identifiable {
    public nonisolated let id = UUID()
    public let link: SecretRequestLink
    public private(set) var phase: SecretEntryPhase = .loading
    /// The typed value. Bound to the secure field, cleared by `clear()`.
    public var value: String = ""

    private let box: any SecretRequestBox
    private let auth: any BiometricAuthenticating

    public init(link: SecretRequestLink, box: any SecretRequestBox = SecretRequestClient(),
                auth: any BiometricAuthenticating = LocalBiometricAuthenticator()) {
        self.link = link; self.box = box; self.auth = auth
    }

    /// The box the value goes to.
    public var host: String { link.host }

    /// Whether Send can go: a value typed and the request ready (or
    /// failed in a way that trying again could fix).
    public var canSend: Bool {
        guard !value.isEmpty else { return false }
        switch phase {
        case .ready: return true
        case .failed(let error, let details): return details != nil && !error.isFinal
        default: return false
        }
    }

    /// Unlocks with Face ID or Touch ID (or the device passcode), then
    /// reads the request. A device with no way to unlock at all goes
    /// straight on: the link alone answers the request in a browser too.
    public func start() async {
        phase = .loading
        if auth.availableMethodName() != nil {
            let unlocked = (try? await auth.authenticate(reason: "Send a secret to the agent that asked for it")) ?? false
            guard unlocked else { phase = .locked; return }
        }
        do {
            phase = .ready(try await box.details(for: link))
        } catch let error as SecretRequestError {
            phase = .failed(error, details: nil)
        } catch {
            phase = .failed(.unreachable, details: nil)
        }
    }

    /// Posts the value. On success the value is wiped at once.
    public func send() async {
        let details: SecretRequestDetails
        switch phase {
        case .ready(let d): details = d
        case .failed(let error, let d?) where !error.isFinal: details = d
        default: return
        }
        guard !value.isEmpty else { return }
        phase = .sending(details)
        do {
            try await box.submit(value, details: details, to: link)
            clear()
            phase = .sent(label: details.label)
        } catch let error as SecretRequestError {
            if error.isFinal { clear() }
            phase = .failed(error, details: details)
        } catch {
            phase = .failed(.unreachable, details: details)
        }
    }

    /// Wipes the typed value.
    public func clear() {
        value = ""
    }
}

extension SecretRequestClient: SecretRequestBox {}
