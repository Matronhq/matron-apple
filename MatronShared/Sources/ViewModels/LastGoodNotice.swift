import Foundation

/// The line a screen shows under a list it could not refresh: how old the
/// copy on screen is.
public enum LastGoodNotice {
    /// "Showing what was loaded 5 minutes ago".
    public static func text(loadedAt: Date, now: Date = Date()) -> String {
        "Showing what was loaded \(age(from: loadedAt, to: now)) ago"
    }

    static func age(from loadedAt: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(loadedAt)))
        if seconds < 60 { return "less than a minute" }
        let minutes = seconds / 60
        if minutes < 60 { return count(minutes, "minute") }
        let hours = minutes / 60
        if hours < 24 { return count(hours, "hour") }
        return count(hours / 24, "day")
    }

    private static func count(_ value: Int, _ unit: String) -> String {
        "\(value) \(unit)\(value == 1 ? "" : "s")"
    }
}
