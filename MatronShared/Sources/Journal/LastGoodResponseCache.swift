import Foundation
import CryptoKit

/// The last good answer to a request, with when it was fetched.
public struct LastGood<Value: Sendable>: Sendable {
    public let value: Value
    public let savedAt: Date

    public init(value: Value, savedAt: Date) {
        self.value = value
        self.savedAt = savedAt
    }
}

/// The screens that keep a last good answer. One file each.
///
/// Only lists the user can already read on the screen belong here. Nothing
/// from sign-in, pairing, a secret-entry form or an approval is ever kept.
public enum LastGoodKey: String, Sendable, CaseIterable {
    case memories
    case routines
    case devices
    case roster
    case pins
}

/// A list request's place among the others (`JournalAPI.lastGoodMark`).
struct LastGoodMark: Sendable {
    /// How many writes had changed the list when it went out.
    let changes: Int
    /// Its number, counting up.
    let request: Int
}

/// A small on-disk copy of the last good answer to a few list requests, so
/// a screen that is fetched over HTTP has something to show with no
/// connection.
///
/// It holds the journal's own JSON (pins: the same shape, written by
/// `keepPins`), re-read through the same decoder as a live answer, so a
/// build that reads a field differently reads the copy the same way. One directory per signed-in account, named by a hash,
/// excluded from backups. Sign-out calls `removeAll()` on each live cache
/// and `removeAllOnDisk()` for anything left by earlier launches.
public final class LastGoodResponseCache: @unchecked Sendable {
    private let directory: URL
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    /// Set by `removeAll()`: a request that was in flight at sign-out must
    /// not write the previous account's list back to disk.
    private var isClosed = false

    public init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.now = now
    }

    /// Root of every account's copies, under the app's own folder in
    /// Application Support (Caches can be emptied by the system at any
    /// time, which is exactly when the copy is wanted).
    public static var rootDirectory: URL {
        #if DEBUG
        // The Mac unit tests run inside the unsandboxed app, so without
        // this a test that wipes the copies would wipe the developer's own.
        if NSClassFromString("XCTestCase") != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("matron-tests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
                .appendingPathComponent("LastGood", isDirectory: true)
        }
        #endif
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Matron", isDirectory: true)
            .appendingPathComponent("LastGood", isDirectory: true)
    }

    /// The directory for one account. Named by a hash so the account id
    /// does not appear in the file system.
    public static func directory(forAccount accountID: String) -> URL {
        let digest = SHA256.hash(data: Data(accountID.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return rootDirectory.appendingPathComponent(name, isDirectory: true)
    }

    /// Deletes every account's copies.
    public static func removeAllOnDisk() {
        try? FileManager.default.removeItem(at: rootDirectory)
    }

    /// Keeps `data` as the last good answer for `key`.
    public func save(_ data: Data, for key: LastGoodKey) {
        lock.lock(); defer { lock.unlock() }
        guard !isClosed else { return }
        let fileManager = FileManager.default
        do {
            if !fileManager.fileExists(atPath: directory.path) {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                var url = directory
                try? url.setResourceValues(values)
            }
            let url = fileURL(for: key)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try? fileManager.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
        } catch {
            // No copy this time; the next good answer tries again.
        }
    }

    /// The last good answer for `key` and when it was saved, or nil.
    public func entry(for key: LastGoodKey) -> (data: Data, savedAt: Date)? {
        lock.lock(); defer { lock.unlock() }
        guard !isClosed else { return nil }
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let saved = attributes[.modificationDate] as? Date
        else { return nil }
        return (data, saved)
    }

    /// Forgets the answer for `key` (the journal said the list is gone).
    public func remove(_ key: LastGoodKey) {
        lock.lock(); defer { lock.unlock() }
        // After sign-out the files are no longer this cache's: a later
        // sign-in to the same account may have saved its own.
        guard !isClosed else { return }
        try? FileManager.default.removeItem(at: fileURL(for: key))
    }

    /// Deletes this account's copies and refuses later writes.
    public func removeAll() {
        lock.lock(); defer { lock.unlock() }
        isClosed = true
        try? FileManager.default.removeItem(at: directory)
    }

    private func fileURL(for key: LastGoodKey) -> URL {
        directory.appendingPathComponent(key.rawValue + ".json", isDirectory: false)
    }
}

extension JournalAPI {
    /// Keeps a good answer for later. A no-op without a cache (the share
    /// extension, one-off clients), and for an answer that is out of date
    /// (`lastGoodMark`).
    func rememberLastGood(_ obj: [String: Any], as key: LastGoodKey, since mark: LastGoodMark) {
        guard isNewestAnswer(mark, for: key) else { return }
        guard let lastGoodCache, JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj)
        else { return }
        lastGoodCache.save(data, for: key)
    }

    /// Whether an answer still counts (`lastGoodMark`), and from here on is
    /// the one later answers are held against.
    private func isNewestAnswer(_ mark: LastGoodMark, for key: LastGoodKey) -> Bool {
        guard mark.changes == lastGoodChanges[key, default: 0], mark.request > lastGoodKept[key, default: 0] else { return false }
        lastGoodKept[key] = mark.request
        return true
    }

    /// The list a successful write to `path` changes, if one is kept. Pins
    /// are not here: `PinsStore` keeps the list it shows (`keepPins`).
    static func lastGoodKey(changedBy path: String) -> LastGoodKey? {
        if path.hasPrefix("/memories") { return .memories }
        if path.hasPrefix("/routines") { return .routines }
        // Approving a pairing adds a device; previewing a code changes
        // nothing.
        if path.hasPrefix("/devices") || path.hasPrefix("/pair/approve") { return .devices }
        return nil
    }

    /// Whether a write takes something off a list. Only then does a 404 say
    /// the list has changed; for any other write (a box's defaults, its
    /// protection) it can be an older journal without that route, with the
    /// box still there.
    static func isRemoval(method: String, path: String) -> Bool {
        method == "DELETE" || path.hasSuffix("/revoke")
    }

    /// A write went through: the kept list no longer matches the journal,
    /// so it is dropped until the next good list answer replaces it. With
    /// no connection the screen then shows nothing rather than a list from
    /// before the change.
    func forgetLastGood(changedBy path: String) {
        guard let key = Self.lastGoodKey(changedBy: path) else { return }
        lastGoodChanges[key, default: 0] += 1
        lastGoodCache?.remove(key)
    }

    /// Where `key`'s list stands before a list request goes out. Passed
    /// back to `rememberLastGood`, which keeps the answer only if no write
    /// went through meanwhile and no later request has answered already: an
    /// answer from before either must not be kept after it.
    func lastGoodMark(_ key: LastGoodKey) -> LastGoodMark {
        lastGoodRequests += 1
        return LastGoodMark(changes: lastGoodChanges[key, default: 0], request: lastGoodRequests)
    }

    /// The journal no longer offers this list (an older journal answers
    /// 404): the copy from when it did goes too. An answer like any other:
    /// one that is out of date changes nothing, and a list from before it
    /// is not kept after it.
    func forgetLastGood(_ key: LastGoodKey, since mark: LastGoodMark) {
        guard isNewestAnswer(mark, for: key) else { return }
        lastGoodCache?.remove(key)
    }

    /// The last good answer for `key`, read through the live decoder. A
    /// copy the decoder no longer accepts reads as none.
    func lastGood<Value: Sendable>(_ key: LastGoodKey,
                                   decode: ([String: Any]) throws -> Value?) -> LastGood<Value>? {
        guard let entry = lastGoodCache?.entry(for: key),
              let obj = (try? JSONSerialization.jsonObject(with: entry.data)) as? [String: Any],
              let value = try? decode(obj)
        else { return nil }
        return LastGood(value: value, savedAt: entry.savedAt)
    }
}
