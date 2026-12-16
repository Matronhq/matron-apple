import Foundation

/// One agent reply to a message the user sent: shown under that message in
/// the Coordinator's "Your requests".
public struct AskAnswer: Equatable, Identifiable, Sendable {
    public let seq: Int64
    public let date: Date
    public let text: String

    public var id: Int64 { seq }

    public init(seq: Int64, date: Date, text: String) {
        self.seq = seq
        self.date = date
        self.text = text
    }
}
