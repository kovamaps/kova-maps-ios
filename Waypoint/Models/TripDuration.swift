import Foundation

/// How long the rest of a trip will take, worded the same everywhere it is shown: the trip bar,
/// the share text, the car's phone screen, the Live Activity and the Next Destination widget.
/// Below an hour in minutes ("45 min"); from an hour, hours and minutes as Apple Maps shows them
/// ("1:20" over "hr", "2:05" over "hrs"), so a long drive does not read "80 min".
/// Compiled into the app and the widget extension, which get whole minutes.
enum TripDuration {
    /// Whole minutes left, never under one: a trip still under way is not "0 min".
    static func minutes(seconds: TimeInterval) -> Int {
        max(1, Int((max(seconds, 0) / 60).rounded()))
    }

    /// A number and its unit, for the trip bar's column: ("45", "min"), ("1:20", "hr"),
    /// ("2:05", "hrs").
    static func stat(minutes: Int) -> (value: String, label: String) {
        let minutes = max(1, minutes)
        guard minutes >= 60 else { return ("\(minutes)", "min") }
        let hours = minutes / 60
        return ("\(hours):\(String(format: "%02d", minutes % 60))", hours >= 2 ? "hrs" : "hr")
    }

    /// In a line of text: "45 min", "1:20 hr", "2:05 hrs".
    static func text(minutes: Int) -> String {
        let (value, label) = stat(minutes: minutes)
        return "\(value) \(label)"
    }

    /// The Dynamic Island's compact form: "45m", "1:20".
    static func compact(minutes: Int) -> String {
        let minutes = max(1, minutes)
        return minutes >= 60 ? stat(minutes: minutes).value : "\(minutes)m"
    }

    /// Read aloud by VoiceOver: "45 minutes", "1 hour 20 minutes", "2 hours".
    static func spoken(minutes: Int) -> String {
        let minutes = max(1, minutes)
        let hours = minutes / 60, rest = minutes % 60
        var parts: [String] = []
        if hours > 0 { parts.append(hours == 1 ? "1 hour" : "\(hours) hours") }
        if rest > 0 || hours == 0 { parts.append(rest == 1 ? "1 minute" : "\(rest) minutes") }
        return parts.joined(separator: " ")
    }
}
