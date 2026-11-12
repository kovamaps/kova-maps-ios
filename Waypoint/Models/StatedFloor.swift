import Foundation

/// The floor a place's own address states, where it states one: "Level 2", "3rd Floor",
/// "Upper Level". Apple's place search has no floor field, but many mall and tower addresses
/// carry the floor in words, and that is the only floor information there is for a store no one
/// has mapped indoors. Counted the way the building's own signs count: 1 is the ground floor.
enum StatedFloor {
    static func floor(in text: String?) -> Int? {
        guard let text, !text.isEmpty else { return nil }
        let lower = text.lowercased()
        // "level 2", "floor 3", "fl 2", "lvl. 1"; then "2nd floor", "3rd level".
        let patterns = [
            #"\b(?:level|lvl|floor|flr|fl)\.?\s*#?\s*(\d{1,2})\b"#,
            #"\b(\d{1,2})(?:st|nd|rd|th)\s+(?:floor|level|flr|fl)\b"#,
        ]
        for pattern in patterns {
            if let match = lower.range(of: pattern, options: .regularExpression),
               let digits = lower[match].range(of: #"\d{1,2}"#, options: .regularExpression),
               let number = Int(lower[match][digits]), (1...60).contains(number) {
                return number
            }
        }
        let words: [(String, Int)] = [
            ("ground floor", 1), ("ground level", 1), ("street level", 1), ("first floor", 1),
            ("lower level", 1), ("second floor", 2), ("upper level", 2), ("third floor", 3),
        ]
        return words.first { lower.contains($0.0) }?.1
    }

    /// The same floor in the numbering the venue's mapped places use. OpenStreetMap counts the
    /// ground floor as 0 in some venues and 1 in others; a venue that has a floor 0 is counting
    /// from zero, so "Level 2" there is its floor 1.
    static func level(forStatedFloor floor: Int, venueLevels: [Double]) -> Double {
        venueLevels.contains(0) ? Double(floor - 1) : Double(floor)
    }

    /// What the directory shows beside a place. Nothing at all when the floor isn't known:
    /// "Floor not mapped" on every row of a mall told the reader nothing they could use.
    static func label(for floors: [Double]) -> String? {
        guard !floors.isEmpty else { return nil }
        if floors == [0] { return "Ground floor" }
        return "Floor " + floors.map { $0 == 0 ? "G" : IndoorLevel(value: $0).label }.joined(separator: ", ")
    }
}
