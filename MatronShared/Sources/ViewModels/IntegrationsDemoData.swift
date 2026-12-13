#if DEBUG
import Foundation
import MatronJournal
import MatronModels

/// Made-up integrations for screenshots and previews, while the journal's
/// integrations routes are not deployed. DEBUG builds only; launched with
/// `MATRON_DEBUG_INTEGRATIONS_DEMO` (see `IntegrationIdentities`).
public actor IntegrationsDemoData: IntegrationsProviding {
    private var integrations: [Integration]
    private var nextID: Int64 = 906

    public init() {
        let now = Date()
        integrations = [
            Integration(id: 901, slug: "github", displayName: "GitHub",
                        scopes: [.messages, .notices, .questions, .updateOwn],
                        lastWriteAt: now.addingTimeInterval(-120), writesToday: 37,
                        feedConvoID: "feed-github", createdAt: now.addingTimeInterval(-86_400 * 12)),
            Integration(id: 902, slug: "backups", displayName: "Nightly backups",
                        scopes: [.messages, .notices, .updateOwn], pushLevel: .quiet,
                        lastWriteAt: now.addingTimeInterval(-3600 * 7), writesToday: 2,
                        feedConvoID: "feed-backups", createdAt: now.addingTimeInterval(-86_400 * 40)),
            Integration(id: 903, slug: "uptime", displayName: "Uptime monitor",
                        scopes: [.messages, .notices, .updateOwn],
                        lastWriteAt: now.addingTimeInterval(-60 * 18), writesToday: 11,
                        suspendedAt: now.addingTimeInterval(-3600 * 3),
                        feedConvoID: "feed-uptime", createdAt: now.addingTimeInterval(-86_400 * 5)),
            Integration(id: 904, slug: "old-relay", displayName: "Old webhook relay",
                        scopes: [.messages], lastWriteAt: now.addingTimeInterval(-86_400 * 9),
                        revokedAt: now.addingTimeInterval(-86_400 * 8), feedConvoID: "feed-relay",
                        createdAt: now.addingTimeInterval(-86_400 * 90)),
            Integration(id: 905, slug: "", displayName: "Staging deploys", scopes: [.messages],
                        revokedAt: now.addingTimeInterval(-86_400 * 30), removedAt: now.addingTimeInterval(-86_400 * 21),
                        createdAt: now.addingTimeInterval(-86_400 * 120)),
        ]
    }

    private static func demoToken() -> String {
        "mti_" + (0..<64).map { _ in String("0123456789abcdef".randomElement()!) }.joined()
    }

    private func index(of id: Int64) throws -> Int {
        guard let i = integrations.firstIndex(where: { $0.id == id }) else { throw JournalAPIError.notFound }
        return i
    }

    private func with(_ i: Integration, name: String? = nil, scopes: [IntegrationScope]? = nil,
                      push: IntegrationPushLevel? = nil, revokedAt: Date? = nil,
                      confirmed: Bool = false) -> Integration {
        Integration(id: i.id, slug: i.slug, displayName: name ?? i.displayName, scopes: scopes ?? i.scopes,
                    pushLevel: push ?? i.pushLevel, lastWriteAt: i.lastWriteAt, writesToday: i.writesToday,
                    revokedAt: revokedAt ?? i.revokedAt, removedAt: i.removedAt,
                    suspendedAt: confirmed ? nil : i.suspendedAt, feedConvoID: i.feedConvoID, createdAt: i.createdAt)
    }

    public func listIntegrations() async throws -> [Integration] { integrations }

    public func createIntegration(slug: String, displayName: String,
                                  scopes: [IntegrationScope]) async throws -> IntegrationToken {
        guard !integrations.contains(where: { $0.slug == slug && !$0.isRevoked }) else {
            throw IntegrationError.slugTaken
        }
        let integration = Integration(id: nextID, slug: slug, displayName: displayName, scopes: scopes,
                                      feedConvoID: "feed-\(slug)", createdAt: Date())
        nextID += 1
        integrations.append(integration)
        return IntegrationToken(integration: integration, token: Self.demoToken())
    }

    public func updateIntegration(id: Int64, displayName: String?, scopes: [IntegrationScope]?,
                                  pushLevel: IntegrationPushLevel?) async throws -> Integration {
        let i = try index(of: id)
        let updated = with(integrations[i], name: displayName, scopes: scopes, push: pushLevel)
        integrations[i] = updated
        return updated
    }

    public func widenIntegrationScopes(id: Int64, name: String, scopes: [IntegrationScope]) async throws -> Integration {
        try await updateIntegration(id: id, displayName: nil, scopes: scopes, pushLevel: nil)
    }

    public func confirmIntegration(id: Int64, name: String) async throws -> Integration {
        let i = try index(of: id)
        guard integrations[i].isSuspended else { throw IntegrationError.notSuspended }
        let updated = with(integrations[i], confirmed: true)
        integrations[i] = updated
        return updated
    }

    public func rotateIntegrationToken(id: Int64, name: String) async throws -> IntegrationToken {
        let i = try index(of: id)
        guard !integrations[i].isRevoked else { throw IntegrationError.revoked }
        return IntegrationToken(integration: integrations[i], token: Self.demoToken())
    }

    public func revokeIntegration(id: Int64) async throws -> Integration {
        let i = try index(of: id)
        let updated = with(integrations[i], revokedAt: Date())
        integrations[i] = updated
        return updated
    }

    public func removeIntegration(id: Int64) async throws -> Int {
        let i = try index(of: id)
        guard integrations[i].isRevoked else { throw IntegrationError.live }
        integrations[i] = integrations[i].removed(at: Date())
        return 0
    }

    public func integrationWrites(id: Int64, limit: Int) async throws -> [IntegrationWrite] {
        let now = Date()
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        return [
            IntegrationWrite(id: "w6", at: ago(2), route: "/integration/v1/messages", httpStatus: 201, result: .ok),
            IntegrationWrite(id: "w5", at: ago(14), route: "/integration/v1/items", httpStatus: 201, result: .ok,
                             itemNum: 412, itemKind: "question"),
            IntegrationWrite(id: "w4", at: ago(15), route: "/integration/v1/items", httpStatus: 201, result: .replay,
                             itemNum: 412, itemKind: "question"),
            IntegrationWrite(id: "w3", at: ago(41), route: "/integration/v1/items/it_1/comments", httpStatus: 201,
                             result: .ok, itemNum: 398),
            IntegrationWrite(id: "w2", at: ago(63), route: "/integration/v1/items", httpStatus: 403, result: .rejected,
                             itemKind: "task"),
            IntegrationWrite(id: "w1", at: ago(64), route: "/integration/v1/messages", httpStatus: 429,
                             result: .limited, count: 12),
        ].prefix(limit).map { $0 }
    }

    public func integrationChanges(id: Int64, limit: Int) async throws -> [IntegrationChange] {
        let now = Date()
        if let removed = integrations.first(where: { $0.id == id && $0.isRemoved }) {
            func at(_ date: Date?) -> Date { date ?? now }
            return [
                IntegrationChange(id: "r3", at: at(removed.removedAt), action: "remove", actor: "alice's Mac"),
                IntegrationChange(id: "r2", at: at(removed.revokedAt), action: "revoke", actor: "alice's iPhone"),
                IntegrationChange(id: "r1", at: at(removed.createdAt), action: "create", actor: "alice's Mac"),
            ].prefix(limit).map { $0 }
        }
        return [
            IntegrationChange(id: "c3", at: now.addingTimeInterval(-86_400 * 2), action: "scopes", actor: "alice's Mac",
                              detail: "Added: ask questions"),
            IntegrationChange(id: "c2", at: now.addingTimeInterval(-86_400 * 6), action: "rotate",
                              actor: "alice's iPhone"),
            IntegrationChange(id: "c1", at: now.addingTimeInterval(-86_400 * 12), action: "create", actor: "alice's Mac"),
        ].prefix(limit).map { $0 }
    }
}
#endif
