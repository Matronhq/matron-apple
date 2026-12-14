import Foundation
import Observation
import MatronJournal
import MatronModels

/// Reads a shared secret's details from its viewer and sends the signed
/// View tap for the value. Behind a seam so tests run without a network.
public protocol SecretViewBox: Sendable {
    func details(for link: SecretViewLink) async throws -> SecretViewDetails
    func reveal(details: SecretViewDetails, approval: SignedApproval, from link: SecretViewLink) async throws -> SecretViewValue
}

extension SecretViewClient: SecretViewBox {}

/// Drives the View secret sheet: reads the share from its link, signs a
/// tap on the card's View button with this device's key (Face ID or Touch
/// ID), sends that signature to the box, and shows the value it sends back.
///
/// The tap is signed exactly as a step-up tap on the card would be, over
/// the card as the journal stores it, but it is never sent to the journal:
/// only the box that holds the value checks it.
///
/// The value lives in `phase` while the sheet is open and nowhere else. It
/// is never logged, saved or put in the journal, and `clear()` wipes it
/// when the sheet closes or the app goes to the background.
@MainActor @Observable
public final class SecretViewModel: Identifiable {
    public nonisolated let id = UUID()
    public let link: SecretViewLink
    public private(set) var phase: SecretViewPhase = .loading

    private let box: any SecretViewBox
    private let api: any ItemsProviding
    private let signer: ApprovalSigner?
    private var oneTime = true

    public init(link: SecretViewLink, api: any ItemsProviding, signer: ApprovalSigner?,
                box: any SecretViewBox = SecretViewClient()) {
        self.link = link; self.api = api; self.signer = signer; self.box = box
    }

    /// The viewer the value comes from.
    public var host: String { link.host }

    /// The value on screen, if any.
    public var value: SecretViewValue? {
        if case .shown(let value) = phase { return value }
        return nil
    }

    /// Reads the share, asks for the user's approval and fetches the value.
    public func start() async {
        phase = .loading
        do {
            let details = try await box.details(for: link)
            oneTime = details.oneTime
            guard details.approvalRequired else {
                // The card says Face ID; a link that says otherwise is not
                // the one the bridge put there.
                throw SecretViewError.mismatch("This card's link doesn't ask for Face ID, so the app won't open it. Ask the agent to share the secret again.")
            }
            let approval = try await sign()
            let value = try await box.reveal(details: details, approval: approval, from: link)
            phase = .shown(value)
        } catch let error as SecretViewError {
            phase = .failed(error)
        } catch ApprovalKeyFailure.cancelled {
            phase = .cancelled
        } catch is CancellationError {
            phase = .cancelled
        } catch let error as ApprovalError {
            phase = .failed(.noKey(error.localizedDescription))
        } catch {
            phase = .failed(.failed(error.localizedDescription))
        }
    }

    /// The signed tap on View, over the card as the journal stores it now.
    private func sign() async throws -> SignedApproval {
        let fresh: TrackerItem
        do {
            fresh = try await api.item(id: link.itemID).item
        } catch {
            throw SecretViewError.unreachable
        }
        guard SecretViewLink(item: fresh) == link else {
            // Closed: viewed already, or expired (the bridge cancels it).
            if fresh.state != .open { throw fresh.resolution == .cancelled ? SecretViewError.expired : SecretViewError.viewed }
            throw SecretViewError.mismatch("This card changed. Close it and open it again.")
        }
        guard let request = StepUpTap.request(item: fresh, comment: nil, label: SecretViewLink.action) else {
            throw SecretViewError.mismatch("This card changed. Close it and open it again.")
        }
        guard let signer else { throw SecretViewError.noKey(ApprovalError.noKeyOnThisDevice.localizedDescription) }
        guard let approval = try await signer(request) else {
            // The account has no approval key: the box only opens the
            // value to a signed tap, so there is nothing to send.
            throw SecretViewError.noKey("Viewing a secret needs an approval key. Set one up in Settings ▸ Approval keys.")
        }
        return approval
    }

    /// Wipes the value. A sheet still open then says it was hidden.
    public func clear() {
        if case .shown = phase { phase = .cleared(oneTime: oneTime) }
    }
}
