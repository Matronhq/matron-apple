import Foundation
@testable import MatronJournal

/// Scriptable fake socket. Push server frames with `serve(_:)`; closing
/// finishes the incoming stream so `receiveText` throws `socketClosed`.
final class FakeWebSocketConnection: WebSocketConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var incoming: [String] = []
    private var waiters: [CheckedContinuation<String, Error>] = []
    private var closed = false
    private var _sent: [String] = []
    /// Read under the lock: the engine sends from its own task while a
    /// test polls this.
    var sent: [String] { lock.withLock { _sent } }
    var pingError: Error?
    /// Makes `ping` wait until the socket closes instead of answering.
    var pingHangs = false

    func serve(_ text: String) {
        lock.lock()
        if let waiter = waiters.first {
            waiters.removeFirst()
            lock.unlock()
            waiter.resume(returning: text)
        } else {
            incoming.append(text)
            lock.unlock()
        }
    }

    func closeFromServer() {
        lock.lock()
        closed = true
        let pending = waiters
        waiters = []
        let pings = pingsOutliveClose ? [] : heldPings
        if !pingsOutliveClose { heldPings = [] }
        lock.unlock()
        pending.forEach { $0.resume(throwing: JournalConnectionError.socketClosed) }
        pings.forEach { $0.resume(throwing: JournalConnectionError.socketClosed) }
    }

    private var pingsHeld = false
    private var pingsOutliveClose = false
    private var heldPings: [CheckedContinuation<Void, Error>] = []
    private var _pingCount = 0
    /// Pings asked for so far.
    var pingCount: Int { lock.withLock { _pingCount } }

    /// From now on a ping waits for `releasePings()` (or the socket
    /// closing) before its pong: the journal still busy with what came
    /// before it. `evenAfterClose`: closing does not end the wait either,
    /// as a transport whose pong handler never fires.
    func holdPings(evenAfterClose: Bool = false) {
        lock.withLock {
            pingsHeld = true
            pingsOutliveClose = evenAfterClose
        }
    }

    func releasePings() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            pingsHeld = false
            defer { heldPings = [] }
            return heldPings
        }
        waiting.forEach { $0.resume() }
    }

    private func heldPing() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            _pingCount += 1
            if pingsHeld, !closed || pingsOutliveClose {
                heldPings.append(continuation)
                lock.unlock()
            } else {
                let closed = closed && pingsHeld
                lock.unlock()
                if closed { continuation.resume(throwing: JournalConnectionError.socketClosed) } else { continuation.resume() }
            }
        }
    }

    private var holdAfter: Int?
    private var held: [CheckedContinuation<Void, Never>] = []
    /// Sends currently waiting at the gate.
    var heldCount: Int { lock.withLock { held.count } }

    /// From now on, a send made once `n` frames have gone out waits until
    /// `releaseHeldSends()`. Lets a test freeze the engine mid-send.
    func holdSends(after n: Int) { lock.withLock { holdAfter = n } }

    private var holdContaining: String?
    /// From now on, a send whose frame contains `text` waits at the gate.
    func holdSends(containing text: String) { lock.withLock { holdContaining = text } }

    /// Lets only the send that has waited longest through. The gate stays.
    func releaseOldestHeldSend() {
        lock.withLock { held.isEmpty ? nil : held.removeFirst() }?.resume()
    }

    func releaseHeldSends() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holdAfter = nil
            holdContaining = nil
            let waiting = held
            held = []
            return waiting
        }
        waiting.forEach { $0.resume() }
    }

    func sendText(_ text: String) async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if holdAfter.map({ _sent.count >= $0 }) ?? false || holdContaining.map(text.contains) ?? false {
                held.append(continuation)
                lock.unlock()
            } else {
                lock.unlock()
                continuation.resume()
            }
        }
        lock.lock()
        defer { lock.unlock() }
        if closed { throw JournalConnectionError.socketClosed }
        _sent.append(text)
    }

    func receiveText() async throws -> String {
        // One critical section: checking `incoming` and registering the
        // waiter under separate locks lets a frame served in between sit in
        // `incoming` with nobody reading it, and the test times out.
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !incoming.isEmpty {
                let next = incoming.removeFirst()
                lock.unlock()
                continuation.resume(returning: next)
            } else if closed {
                lock.unlock()
                continuation.resume(throwing: JournalConnectionError.socketClosed)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func ping() async throws {
        if let pingError { throw pingError }
        try await heldPing()
        if pingHangs {
            // A black-holed socket: the pong never comes, until it closes.
            while !isClosed { try await Task.sleep(for: .milliseconds(10)) }
            throw JournalConnectionError.socketClosed
        }
    }

    func close() { closeFromServer() }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// Convenience: last sent frame decoded as a JSON object.
    var lastSentObject: [String: Any]? {
        guard let last = sent.last else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(last.utf8))) as? [String: Any]
    }
}

/// Hands out pre-built fake connections in order; records connect calls.
final class FakeConnector: WebSocketConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [FakeWebSocketConnection]
    private var _connectCount = 0
    var connectCount: Int { lock.withLock { _connectCount } }
    var connectError: Error?

    init(_ connections: [FakeWebSocketConnection]) { queue = connections }

    func connect(to url: URL) async throws -> any WebSocketConnection {
        lock.lock()
        defer { lock.unlock() }
        _connectCount += 1
        if let connectError { throw connectError }
        guard !queue.isEmpty else { throw JournalConnectionError.socketClosed }
        return queue.removeFirst()
    }
}

/// Simulates the journal server: replies to hello with events > cursor from
/// a canonical journal, then kills the connection after a random number of
/// frames. Every reconnect resumes from whatever cursor the client sends —
/// exactly the real server's contract.
final class ChaosServerConnector: WebSocketConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private let journal: [String]        // journalLine(seq:) strings, seq 1...N
    private let headSeq: Int64
    private var _connectCount = 0
    var connectCount: Int { lock.withLock { _connectCount } }

    init(journal: [String], headSeq: Int64) {
        self.journal = journal
        self.headSeq = headSeq
    }

    func connect(to url: URL) async throws -> any WebSocketConnection {
        lock.withLock { _connectCount += 1 }
        return ChaosServerConnection(journal: journal, headSeq: headSeq)
    }
}

final class ChaosServerConnection: WebSocketConnection, @unchecked Sendable {
    private let inner = FakeWebSocketConnection()
    private let journal: [String]
    private let headSeq: Int64

    init(journal: [String], headSeq: Int64) {
        self.journal = journal
        self.headSeq = headSeq
    }

    func sendText(_ text: String) async throws {
        // Intercept the hello to learn the client's cursor; ignore other ops.
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              obj["op"] as? String == "hello"
        else {
            try await inner.sendText(text)
            return
        }
        let cursor = (obj["cursor"] as? NSNumber)?.int64Value ?? 0
        inner.serve(#"{"kind":"control","op":"hello_ok","seq":\#(headSeq)}"#)
        let remaining = journal.dropFirst(Int(cursor))
        let cutAfter = Int.random(in: 1...12) // kill mid-replay, often mid-batch
        for (offset, line) in remaining.enumerated() {
            if offset == cutAfter {
                inner.closeFromServer()
                return
            }
            inner.serve(line)
        }
        // Served to the end without cutting: leave the connection open.
    }

    func receiveText() async throws -> String { try await inner.receiveText() }
    func ping() async throws { try await inner.ping() }
    func close() { inner.close() }
}
