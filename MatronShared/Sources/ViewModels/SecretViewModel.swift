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
    /// The task `begin()` started, cancelled by `clear()`.
    private var run: Task<Void, Never>?
    /// A run is under way: one at a time.
    public private(set) var isRunning = false
    /// The signed request went to the box on this run: a one-time secret
    /// may be spent even if the answer never arrives.
    private var revealSent = false
    /// Bumped by every run and by `clear()`. A run whose number has moved
    /// on by the time an await returns drops what it got.
    private var generation = 0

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

    /// Starts a run unless one is under way: a second tap on Try again
    /// must not send a second reveal that could replace the first one's
    /// value with "already viewed".
    public func begin() {
        guard !isRunning else { return }
        run = Task { await self.start() }
    }

    /// Reads the share, asks for the user's approval and fetches the value.
    /// Does nothing while another run is under way. A run that `clear()`
    /// overtook keeps nothing it fetched.
    public func start() async {
        // Cancelled by `clear()` before it began: nothing to do.
        guard !isRunning, !Task.isCancelled else { return }
        isRunning = true
        generation += 1
        let mine = generation
        // A run that `clear()` overtook still holds the turn until it
        // returns: an approval prompt it opened ignores cancellation, and a
        // retry must wait for it rather than queue behind it.
        defer { isRunning = false; run = nil }
        phase = .loading
        revealSent = false
        let outcome: SecretViewPhase
        do {
            let details = try await box.details(for: link)
            guard generation == mine, !Task.isCancelled else { return }
            oneTime = details.oneTime
            guard details.approvalRequired else {
                // The card says Face ID; a link that says otherwise is not
                // the one the bridge put there.
                throw SecretViewError.mismatch("This card's link doesn't ask for Face ID, so the app won't open it. Ask the agent to share the secret again.")
            }
            let approval = try await sign()
            guard generation == mine, !Task.isCancelled else { return }
            revealSent = true
            outcome = .shown(try await box.reveal(details: details, approval: approval, from: link))
        } catch let error as SecretViewError {
            outcome = .failed(error)
        } catch ApprovalKeyFailure.cancelled {
            outcome = .cancelled
        } catch is CancellationError {
            outcome = .cancelled
        } catch let error as ApprovalError {
            outcome = .failed(.noKey(error.localizedDescription))
        } catch {
            outcome = .failed(.failed(error.localizedDescription))
        }
        // Closed or backgrounded meanwhile: the value is dropped here, never
        // stored on a sheet that is gone or hidden.
        guard generation == mine else { return }
        phase = outcome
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

    /// Wipes the value and stops a run under way, whose answer is then
    /// dropped. A sheet still open then says it was hidden.
    public func clear() {
        generation += 1
        run?.cancel()
        switch phase {
        case .shown: phase = .cleared(oneTime: oneTime)
        case .loading:
            // Before the signed request went out nothing was opened, and
            // the user can simply try again.
            phase = revealSent ? .cleared(oneTime: oneTime) : .cancelled
        default: break
        }
    }
}
