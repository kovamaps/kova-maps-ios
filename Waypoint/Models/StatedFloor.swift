import Foundation

/// The floor a place's own address states, where it states one: "Level 2", "3rd Floor",
/// "Upper Level". Apple's place search has no floor field, but many mall and tower addresses
/// carry the floor in words, and that is the only floor information there is for a store no one
/// has mapped indoors. Counted the way the building's own signs count: 1 is the ground floor.
enum StatedFloor {
    /// `groundIsOne` is false where the ground floor is 0 (`VenueFloorSigns.groundIsOne`): "Ground
    /// Floor" is 0 there and "First Floor" the one above it.
    static func floor(in text: String?, groundIsOne: Bool = true) -> Int? {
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
               let number = Int(lower[match][digits]), ((groundIsOne ? 1 : 0)...60).contains(number) {
                return number
            }
        }
        let words: [(String, Int)] = !groundIsOne ? [
            ("ground floor", 0), ("ground level", 0), ("street level", 0), ("first floor", 1),
            ("second floor", 2), ("third floor", 3),
        ] : [
            ("ground floor", 1), ("ground level", 1), ("street level", 1), ("first floor", 1),
            ("lower level", 1), ("second floor", 2), ("upper level", 2), ("third floor", 3),
        ]
        return words.first { lower.contains($0.0) }?.1
    }

    /// The same floor in the numbering the venue's mapped places use. OpenStreetMap counts the
    /// ground floor as 0 in some venues and 1 in others; a venue that has a floor 0 is counting
    /// from zero, so "Level 2" there is its floor 1.
    ///
    /// `offset`, when the venue's own places have settled it (`calibratedOffset`), wins over that
    /// rule: the Apple Maps audit found O'Hare mapped with a floor 0 *and* its level numbers
    /// matching the addresses' floor numbers.
    ///
    /// `names` are the floors' own signs (`IndoorFloorNames`), which an address repeats: "Level 5" is
    /// the floor signed 5, whatever number it's mapped as (Hong Kong's is 2). They win when exactly
    /// one floor has that number on its sign.
    static func level(forStatedFloor floor: Int, venueLevels: [Double], offset: Double? = nil, names: [Double: String] = [:]) -> Double {
        let signed = venueLevels.filter { names[$0].flatMap { Int($0) } == floor }
        if signed.count == 1 { return signed[0] }
        if let offset { return Double(floor) + offset }
        return venueLevels.contains(0) ? Double(floor - 1) : Double(floor)
    }

    /// How a venue's mapped levels relate to the floors addresses state (level = stated +
    /// offset, 0 or -1), voted by the places that have both: an Apple place's stated floor and
    /// its OpenStreetMap twin's levels (one pair per twin: the caller drops repeats). Nil unless
    /// at least two places agree and outvote the other answer two to one; the venue-wide rule
    /// above stands then. Floors stated in words ("Upper Level") vote like numbers do.
    static func calibratedOffset(_ pairs: [(stated: Int, levels: [Double])]) -> Double? {
        var same = 0, oneLower = 0
        for pair in pairs {
            let says = Double(pair.stated)
            let a = pair.levels.contains(says), b = pair.levels.contains(says - 1)
            // A place on both candidate floors (a two-storey store) says nothing.
            if a && !b { same += 1 }
            if b && !a { oneLower += 1 }
        }
        let winner = max(same, oneLower), loser = min(same, oneLower)
        guard winner >= 2, winner >= 2 * loser else { return nil }
        return same > oneLower ? 0 : -1
    }

    /// What the directory shows beside a place. Nothing at all when the floor isn't known:
    /// "Floor not mapped" on every row of a mall told the reader nothing they could use.
    ///
    /// Worded as Apple Maps and the malls' own signs word it: "Level 1" is the ground floor.
    /// `countsFromZero` says the venue's mapped places call the ground floor 0, in which case
    /// every number is one lower than the sign on the wall and is put right here.
    /// `names` are the floors its signs name themselves (`IndoorFloorNames`): those are shown as they are.
    static func label(for floors: [Double], countsFromZero: Bool, names: [Double: String] = [:]) -> String? {
        guard !floors.isEmpty else { return nil }
        let labels = floors.map { floor -> String in
            if let name = names[floor] { return name }
            if floor < 0 { return IndoorLevel(value: floor).label }          // "B1"
            let shown = countsFromZero ? floor + 1 : floor
            return Int(exactly: shown).map(String.init) ?? String(format: "%g", shown)
        }
        return "Level " + labels.joined(separator: ", ")
    }

    /// Whether a venue's mapped floors start at 0. One place on floor 0 settles it.
    static func countsFromZero(_ floors: [[Double]]) -> Bool {
        floors.contains { $0.contains(0) }
    }
}
