import Foundation
import Observation
import MatronModels
import MatronJournal

/// Settings → Integrations: the user's integrations, adding one (its token
/// shown once), and for each: rename, scopes, quiet, rotate the token,
/// revoke, and its two logs. Loads nothing until the screen calls `load()`.
@MainActor @Observable
public final class IntegrationsViewModel {
    public private(set) var integrations: [Integration] = []
    public private(set) var isLoading = false
    /// A call in flight; the buttons wait for it.
    public private(set) var isWorking = false
    /// The last refusal, in words; cleared by the next successful action.
    public var errorMessage: String?
    /// The journal has integrations switched off.
    public private(set) var isDisabled = false
    /// A token just created or rotated, shown once. Never stored: dropping
    /// it (`dismissToken()`) is the last anyone sees of it.
    public var shownToken: IntegrationToken?
    /// The logs of the integration open in the detail view.
    public private(set) var writes: [Integration.ID: [IntegrationWrite]] = [:]
    public private(set) var changes: [Integration.ID: [IntegrationChange]] = [:]

    public let serverURL: URL
    private let api: any IntegrationsProviding
    /// Counts changes made here, so a list that was requested before one
    /// of them cannot overwrite it when it arrives.
    private var changeCount = 0

    public init(api: any IntegrationsProviding, serverURL: URL) {
        self.api = api
        self.serverURL = serverURL
    }

    /// Live integrations first, by name; then revoked ones, then removed
    /// ones (whose "Changes" history the journal keeps).
    public var live: [Integration] { integrations.filter { !$0.isRevoked } }
    public var revoked: [Integration] { integrations.filter { $0.isRevoked && !$0.isRemoved } }
    public var removed: [Integration] { integrations.filter(\.isRemoved) }

    public func integration(id: Integration.ID) -> Integration? { integrations.first { $0.id == id } }

    public func load() async {
        isLoading = true
        defer { isLoading = false }
        let changesBefore = changeCount
        do {
            let list = try await api.listIntegrations()
            isDisabled = false
            errorMessage = nil
            // A change made while the list was on its way is newer than
            // the list: keep it, and read the list again.
            guard changeCount == changesBefore else { return await load() }
            integrations = Self.sorted(list)
        } catch IntegrationError.disabled {
            integrations = []
            isDisabled = true
            errorMessage = nil
        } catch where Self.isCancellation(error) {
            return
        } catch {
            isDisabled = false
            errorMessage = error.localizedDescription
        }
    }

    /// Creates one and shows its token. Returns whether it worked, so the
    /// add sheet knows to close.
    @discardableResult
    public func create(name: String, slug: String, scopes: Set<IntegrationScope>) async -> Bool {
        let cleaned = IntegrationSource.cleanDisplayName(name)
        guard !cleaned.isEmpty else { errorMessage = IntegrationError.nameInvalid.localizedDescription; return false }
        guard IntegrationSlug.isValid(slug) else {
            errorMessage = "A slug is lowercase letters, digits and dashes, up to 32 characters."
            return false
        }
        return await perform {
            let minted = try await self.api.createIntegration(
                slug: slug, displayName: cleaned, scopes: IntegrationScope.allCases.filter(scopes.contains))
            self.replace(minted.integration)
            self.shownToken = minted
        }
    }

    @discardableResult
    public func rename(_ integration: Integration, to name: String) async -> Bool {
        let cleaned = IntegrationSource.cleanDisplayName(name)
        guard !cleaned.isEmpty else { errorMessage = IntegrationError.nameInvalid.localizedDescription; return false }
        guard cleaned != integration.displayName else { return true }
        return await perform {
            self.replace(try await self.api.updateIntegration(id: integration.id, displayName: cleaned,
                                                              scopes: nil, pushLevel: nil))
        }
    }

    @discardableResult
    public func setScopes(_ integration: Integration, _ scopes: Set<IntegrationScope>) async -> Bool {
        let list = IntegrationScope.allCases.filter(scopes.contains)
        // Adding a scope needs Face ID or Touch ID; narrowing doesn't.
        let widens = !scopes.isSubset(of: Set(integration.scopes))
        return await perform {
            if widens {
                self.replace(try await self.api.widenIntegrationScopes(
                    id: integration.id, name: integration.displayName, scopes: list))
                return
            }
            do {
                self.replace(try await self.api.updateIntegration(id: integration.id, displayName: nil,
                                                                  scopes: list, pushLevel: nil))
            } catch IntegrationError.approvalKeyNeeded {
                // The scopes shown here were out of date and the change
                // adds one after all: ask for Face ID and send it signed.
                self.replace(try await self.api.widenIntegrationScopes(
                    id: integration.id, name: integration.displayName, scopes: list))
            }
        }
    }

    @discardableResult
    public func setQuiet(_ integration: Integration, _ quiet: Bool) async -> Bool {
        await perform {
            self.replace(try await self.api.updateIntegration(id: integration.id, displayName: nil, scopes: nil,
                                                              pushLevel: quiet ? .quiet : .normal))
        }
    }

    @discardableResult
    public func rotate(_ integration: Integration) async -> Bool {
        await perform {
            let minted = try await self.api.rotateIntegrationToken(id: integration.id, name: integration.displayName)
            self.replace(minted.integration)
            self.shownToken = minted
        }
    }

    /// Lifts the suspension a panic lock put on it, after Face ID or
    /// Touch ID. Its token is the same one.
    @discardableResult
    public func confirm(_ integration: Integration) async -> Bool {
        await perform {
            self.replace(try await self.api.confirmIntegration(id: integration.id, name: integration.displayName))
        }
    }

    @discardableResult
    public func revoke(_ integration: Integration) async -> Bool {
        await perform { self.replace(try await self.api.revokeIntegration(id: integration.id)) }
    }

    /// Removes an integration, revoking it first if it is live: the
    /// apps offer one step. It stays listed as removed, with only its
    /// change history, until the next load says otherwise.
    @discardableResult
    public func remove(_ integration: Integration) async -> Bool {
        let done = await perform {
            if !integration.isRevoked {
                self.replace(try await self.api.revokeIntegration(id: integration.id))
            }
            _ = try await self.api.removeIntegration(id: integration.id)
            self.replace(integration.removed(at: Date()))
            self.writes[integration.id] = nil
        }
        if done { await load() }
        return done
    }

    public func loadLogs(for integration: Integration) async {
        do {
            // A removed integration keeps only its changes; its writes
            // route answers 404.
            guard !integration.isRemoved else {
                self.changes[integration.id] = try await api.integrationChanges(id: integration.id, limit: 100)
                return
            }
            async let writes = api.integrationWrites(id: integration.id, limit: 100)
            async let changes = api.integrationChanges(id: integration.id, limit: 100)
            self.writes[integration.id] = try await writes
            self.changes[integration.id] = try await changes
        } catch where Self.isCancellation(error) {
            // The detail closed before its logs came: nothing went wrong.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if (error as? URLError)?.code == .cancelled { return true }
        if (error as? JournalAPIError)?.isCancellation == true { return true }
        return Task.isCancelled
    }

    public func dismissToken() { shownToken = nil }

    public var curlExample: String { IntegrationToken.curlExample(serverURL: serverURL) }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) async -> Bool {
        isWorking = true
        defer { isWorking = false }
        do {
            try await work()
            errorMessage = nil
            return true
        } catch ApprovalKeyFailure.cancelled {
            // Backed out of Face ID or Touch ID: nothing changed, and
            // nothing went wrong.
            return false
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func replace(_ integration: Integration) {
        changeCount += 1
        var list = integrations.filter { $0.id != integration.id }
        list.append(integration)
        integrations = Self.sorted(list)
    }

    static func sorted(_ list: [Integration]) -> [Integration] {
        list.sorted {
            if $0.isRevoked != $1.isRevoked { return !$0.isRevoked }
            if $0.isRemoved != $1.isRemoved { return !$0.isRemoved }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }
}
