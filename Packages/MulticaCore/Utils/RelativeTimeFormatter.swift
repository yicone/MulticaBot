import Foundation

public enum RelativeTimeFormatter: Sendable {
    public static func string(from date: Date, relativeTo referenceDate: Date = Date()) -> String {
        let delta = Int(referenceDate.timeIntervalSince(date))
        if delta < 5 {
            return "just now"
        }
        if delta < 60 {
            return "\(delta)s ago"
        }
        let minutes = delta / 60
        if minutes < 60 {
            return "\(minutes)m ago"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours)h ago"
        }
        let days = hours / 24
        return "\(days)d ago"
    }

    public static func elapsedString(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 {
            return "\(clamped)s"
        }
        let minutes = clamped / 60
        let remainingSeconds = clamped % 60
        if minutes < 60 {
            return "\(minutes)m \(twoDigit(remainingSeconds))s"
        }
        let hours = minutes / 60
        let remainingMinutes = minutes % 60
        return "\(hours)h \(twoDigit(remainingMinutes))m"
    }

    private static func twoDigit(_ value: Int) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }
}
