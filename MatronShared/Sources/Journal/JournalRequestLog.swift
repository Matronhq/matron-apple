import Foundation
import MatronModels

/// Keeps slow, large and failed requests to the journal in the diagnostic
/// file, each with what else was being downloaded at the time.
///
/// "The latest replies took ten seconds" can have two causes that look the
/// same from inside the app: the journal answered late, or a big download
/// was filling the connection. The time to the first byte, the bytes that
/// came over the network and the requests alongside tell them apart.
public final class JournalRequestLog: @unchecked Sendable {
    public static let shared = JournalRequestLog()

    /// A request this slow is kept.
    static let slow: Duration = .seconds(2)
    /// So is an answer this big (bytes, unpacked), however quick.
    static let large = 500_000
    /// A download alongside is given its size from here up.
    private static let worthASize = 100_000

    /// What the system measured for one request.
    struct Measured: Sendable, Equatable {
        /// Seconds from sending the request to the first byte of the answer.
        var firstByte: Double?
        /// Bytes of the answer as they came over the network.
        var received: Int?
        /// The protocol, whether the connection was new, and its kind.
        var connection: String?
    }

    /// One request, from `begin` to `end`. Also its task's delegate, to be
    /// handed the system's measurements.
    final class Sent: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        fileprivate let label: String
        fileprivate let began: ContinuousClock.Instant
        private let lock = NSLock()
        private var _measured: Measured?
        var measured: Measured? {
            get { lock.withLock { _measured } }
            set { lock.withLock { _measured = newValue } }
        }

        fileprivate init(label: String, began: ContinuousClock.Instant) {
            self.label = label
            self.began = began
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didFinishCollecting metrics: URLSessionTaskMetrics) {
            guard let last = metrics.transactionMetrics.last else { return }
            var connection = [last.networkProtocolName ?? "unknown protocol"]
            if !last.isReusedConnection { connection.append("new connection") }
            if last.isCellular { connection.append("cellular") }
            if last.isConstrained { connection.append("low data") }
            let firstByte = last.requestStartDate.flatMap { sent in
                last.responseStartDate.map { $0.timeIntervalSince(sent) }
            }
            measured = Measured(firstByte: firstByte, received: Int(last.countOfResponseBodyBytesReceived),
                                connection: connection.joined(separator: ", "))
        }
    }

    private struct Finished {
        let label: String
        let ended: ContinuousClock.Instant
        let received: Int?
        let unpacked: Int
    }

    private let lock = NSLock()
    private var running: [ObjectIdentifier: Sent] = [:]
    /// Requests that ended while one they overlapped was still out.
    private var finished: [Finished] = []
    private let now: @Sendable () -> ContinuousClock.Instant
    private let write: @Sendable (String) -> Void

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
         write: @escaping @Sendable (String) -> Void = { MatronFileLog.append($0) }) {
        self.now = now
        self.write = write
    }

    var runningCount: Int { lock.withLock { running.count } }
    var rememberedCount: Int { lock.withLock { finished.count } }

    func begin(method: String, path: String) -> Sent {
        let sent = Sent(label: Self.label(method: method, path: path), began: now())
        lock.withLock { running[ObjectIdentifier(sent)] = sent }
        return sent
    }

    func end(_ sent: Sent, status: Int, unpacked: Int) {
        finish(sent, unpacked: unpacked) { took in
            guard took >= Self.slow || unpacked >= Self.large || status >= 500 else { return nil }
            let notes = Self.notes(sent.measured, unpacked: unpacked)
            return "\(status) in \(Self.seconds(took)) (\(notes.joined(separator: ", ")))"
        }
    }

    func end(_ sent: Sent, failure: any Error) {
        finish(sent, unpacked: 0) { took in
            if failure is CancellationError || (failure as? URLError)?.code == .cancelled { return nil }
            // The code, not the description: that one can name the address.
            let error = failure as NSError
            let notes = ["\(error.domain) \(error.code)"] + Self.notes(sent.measured, unpacked: nil)
            return "failed in \(Self.seconds(took)) (\(notes.joined(separator: ", ")))"
        }
    }

    private static func notes(_ measured: Measured?, unpacked: Int?) -> [String] {
        var notes: [String] = []
        if let firstByte = measured?.firstByte { notes.append(String(format: "first byte %.2f s", firstByte)) }
        if let received = measured?.received { notes.append(kilobytes(received)) }
        if let unpacked { notes.append("\(kilobytes(unpacked)) unpacked") }
        if let connection = measured?.connection { notes.append(connection) }
        return notes
    }

    private func finish(_ sent: Sent, unpacked: Int, outcome: (Duration) -> String?) {
        let ended = now()
        let line: String? = lock.withLock {
            guard running.removeValue(forKey: ObjectIdentifier(sent)) != nil else { return nil }
            let line = outcome(ended - sent.began).map { outcome in
                let others = alongside(sent)
                return "request \(sent.label): \(outcome)" + (others.isEmpty ? "" : ", alongside: \(others)")
            }
            finished.append(Finished(label: sent.label, ended: ended,
                                     received: sent.measured?.received, unpacked: unpacked))
            let oldest = running.values.map(\.began).min()
            finished.removeAll { done in oldest.map { done.ended < $0 } ?? true }
            return line
        }
        if let line { write(line) }
    }

    /// Every other request that was out at some point during this one, by
    /// route. Called with the lock held.
    private func alongside(_ sent: Sent) -> String {
        var ended: [String: [Finished]] = [:], unfinished: [String: Int] = [:]
        for done in finished where done.ended >= sent.began { ended[done.label, default: []].append(done) }
        for other in running.values { unfinished[other.label, default: 0] += 1 }
        return Set(ended.keys).union(unfinished.keys).sorted().map { label in
            let done = ended[label] ?? [], out = unfinished[label] ?? 0
            var text = label
            if done.count + out > 1 { text += " ×\(done.count + out)" }
            let received = done.compactMap(\.received)
            let measured = !done.isEmpty && received.count == done.count
            let bytes = measured ? received.reduce(0, +) : done.reduce(0) { $0 + $1.unpacked }
            var notes: [String] = []
            if bytes >= Self.worthASize { notes.append(Self.kilobytes(bytes) + (measured ? "" : " unpacked")) }
            if out > 0 { notes.append(done.isEmpty ? "unfinished" : "\(out) unfinished") }
            return text + (notes.isEmpty ? "" : " (\(notes.joined(separator: ", ")))")
        }.joined(separator: ", ")
    }

    /// The route, with what it names taken out: an id says nothing about
    /// the wait. A later part of the path is kept only when it is one of the
    /// journal's own words, and never under a memory: the user names those,
    /// and can pick any word.
    static func label(method: String, path: String) -> String {
        let parts = path.split(separator: "/")
        let userNamed = parts.first == "memories"
        let shown = parts.enumerated().map { index, part in
            index == 0 || (!userNamed && routeWords.contains(String(part))) ? String(part) : ":id"
        }
        return "\(method) /\(shown.joined(separator: "/"))"
    }

    private static let routeWords: Set<String> = [
        "all", "close", "comments", "feed", "finished", "history", "long", "merge", "messages", "missions",
        "preview", "projects", "quiet", "transcript", "voices", "weeks",
    ]

    private static func seconds(_ duration: Duration) -> String {
        let parts = duration.components
        return String(format: "%.2f s", Double(parts.seconds) + Double(parts.attoseconds) * 1e-18)
    }

    private static func kilobytes(_ bytes: Int) -> String {
        bytes == 0 ? "0 KB" : "\(max(1, Int((Double(bytes) / 1000).rounded()))) KB"
    }
}
