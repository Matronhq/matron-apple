import Foundation
import os
import MatronJournal

/// Settings' "Let the Coordinator approve chats and spawns" switch (the
/// journal's `consent` flag on `/coordinator`) and its "Let the
/// Coordinator approve file transfers" switch (`transfer_consent`). Read on
/// `load()`, written optimistically: the toggle moves at once, and a failed
/// `PUT` puts it back and says why.
@Observable @MainActor
public final class CoordinatorConsentStore {
    private static let logger = Logger(subsystem: "chat.matron", category: "coordinator-consent")

    /// `nil` until the journal answers, and for a journal without the
    /// switch — the row hides rather than offering a toggle that does
    /// nothing.
    public private(set) var isEnabled: Bool?
    /// The last failed write, for the row to show. Cleared by the next one.
    public private(set) var errorMessage: String?
    /// The file-transfers switch: `nil` until the journal answers, and for
    /// a journal without it.
    public private(set) var transfersEnabled: Bool?
    /// The last failed write of the file-transfers switch.
    public private(set) var transfersErrorMessage: String?

    private let api: any CoordinatorConsentProviding
    /// Bumped by every write, so a `GET` that started before one is dropped
    /// rather than undoing the user's tap, and only the latest write's
    /// answer moves the toggle.
    private var epoch = 0
    /// The journal's last known value: where a failed write puts the
    /// toggle back to.
    private var confirmed: Bool?
    /// Writes go one at a time, in tap order, so the journal ends on the
    /// user's last tap — two `PUT`s in flight could land the other way round.
    private var lastWrite: Task<Void, Never>?
    /// The same three for the file-transfers switch.
    private var transfersEpoch = 0
    private var transfersConfirmed: Bool?
    private var lastTransfersWrite: Task<Void, Never>?
    /// Writes not yet answered, per switch: a read that overlaps one is dropped.
    private var writesInFlight = 0
    private var transfersWritesInFlight = 0

    public init(api: any CoordinatorConsentProviding) {
        self.api = api
    }

    public func load() async {
        // A read that overlaps a write (one still going out when it starts,
        // or a tap while it is on its way) may carry the value from before
        // the write: it is dropped, and the write's answer stands.
        let startEpoch = epoch
        let consentQuiet = writesInFlight == 0
        do {
            let value = try await api.coordinatorConsent()
            // The transfers read below still runs.
            if consentQuiet, epoch == startEpoch, writesInFlight == 0 {
                confirmed = value
                isEnabled = value
            }
        } catch {
            Self.logger.warning("GET /coordinator failed: \(error.localizedDescription, privacy: .public)")
        }
        let startTransfersEpoch = transfersEpoch
        let transfersQuiet = transfersWritesInFlight == 0
        do {
            let value = try await api.coordinatorTransferConsent()
            guard transfersQuiet, transfersEpoch == startTransfersEpoch, transfersWritesInFlight == 0 else { return }
            transfersConfirmed = value
            transfersEnabled = value
        } catch {
            Self.logger.warning("GET /coordinator (transfers) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func set(_ enabled: Bool) async {
        guard isEnabled != enabled else { return }
        epoch += 1
        let writeEpoch = epoch
        isEnabled = enabled
        errorMessage = nil
        let prior = lastWrite
        writesInFlight += 1
        let write = Task { @MainActor [api] in
            defer { self.writesInFlight -= 1 }
            await prior?.value
            do {
                let stored = try await api.setCoordinatorConsent(enabled) ?? enabled
                self.confirmed = stored
                if self.epoch == writeEpoch { self.isEnabled = stored }
            } catch {
                guard self.epoch == writeEpoch else { return }
                self.isEnabled = self.confirmed
                self.errorMessage = error.localizedDescription
            }
        }
        lastWrite = write
        await write.value
    }

    public func setTransfers(_ enabled: Bool) async {
        guard transfersEnabled != enabled else { return }
        transfersEpoch += 1
        let writeEpoch = transfersEpoch
        transfersEnabled = enabled
        transfersErrorMessage = nil
        let prior = lastTransfersWrite
        transfersWritesInFlight += 1
        let write = Task { @MainActor [api] in
            defer { self.transfersWritesInFlight -= 1 }
            await prior?.value
            do {
                let stored = try await api.setCoordinatorTransferConsent(enabled) ?? enabled
                self.transfersConfirmed = stored
                if self.transfersEpoch == writeEpoch { self.transfersEnabled = stored }
            } catch {
                guard self.transfersEpoch == writeEpoch else { return }
                self.transfersEnabled = self.transfersConfirmed
                self.transfersErrorMessage = error.localizedDescription
            }
        }
        lastTransfersWrite = write
        await write.value
    }
}
