import Foundation

/// The floor a place's own address states, where it states one: "Level 2", "3rd Floor",
/// "Upper Level". Apple's place search has no floor field, but many mall and tower addresses
/// carry the floor in words, and that is the only floor information there is for a store no one
/// has mapped indoors. Counted the way the building's own signs count: 1 is the ground floor.
enum StatedFloor {
    /// `groundIsOne` is false where the ground floor is 0 (`VenueFloorSigns.groundIsOne`): "Ground
    /// Floor" is 0 there and "First Floor" the one above it.
    ///
    /// "Lower Level" is -1 and "Lower Level 2" -2: the floor below the ground where the venue has one, and only
    /// otherwise its ground floor (`lowerLevel`). Not read where the ground floor is 0.
    static func floor(in text: String?, groundIsOne: Bool = true) -> Int? {
        guard let text, !text.isEmpty else { return nil }
        var lower = text.lowercased()
        // Taken out first, so that its number isn't read as "Level 2".
        var depth: Int?
        if let match = lower.firstMatch(of: #/\blower\s+level(?:\s+([1-9]))?\b/#) {
            depth = match.1.flatMap { Int($0) } ?? 1
            lower.removeSubrange(match.range)
        }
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
            ("second floor", 2), ("upper level", 2), ("third floor", 3),
        ]
        return words.first { lower.contains($0.0) }?.1 ?? (groundIsOne ? depth.map { -$0 } : nil)
    }

    /// The floor number on a sign: 1 for "1", "1F", "L1", "Level 1", "Piso 1", "1st floor" and "1. OG". Nil for one that
    /// isn't a floor counted up from the street: "G", "M", "B1", "LG1", "P2", "3A".
    static func number(onSign sign: String) -> Int? {
        if let plain = Int(sign) { return plain }
        let text = sign.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US"))
            .trimmingCharacters(in: .whitespaces)
        if let match = text.wholeMatch(of: #/(?:l|lv|lvl|level|fl|floor|piso|nivel|planta|andar|niveau|etage|og)[\s.]*(-?\d{1,2})/#) { return Int(match.1) }
        if let match = text.wholeMatch(of: #/(\d{1,2})(?:st|nd|rd|th|er|º|ª|°|\.)?\s*/?\s*(?:f|fl|floor|level|piso|nivel|planta|andar|etage|og)/#) { return Int(match.1) }
        return text.wholeMatch(of: #/(\d{1,2})(?:st|nd|rd|th|er|º|ª|°)/#).flatMap { Int($0.1) }
    }

    /// The mapped floor that "Lower Level" (`depth` 1) or "Lower Level 2" is: the one signed so, else the one that far
    /// below the ground. Nil in a venue with neither, whose lower level is its ground floor.
    static func lowerLevel(_ depth: Int, venueLevels: [Double], names: [Double: String] = [:]) -> (level: Double, isSigned: Bool)? {
        let wanted = ["ll\(depth)", "lowerlevel\(depth)"] + (depth == 1 ? ["ll", "lower", "lowerlevel"] : [])
        let signed = venueLevels.filter { names[$0].map { wanted.contains($0.lowercased().filter { !$0.isWhitespace }) } ?? false }
        if signed.count == 1 { return (signed[0], true) }
        let below = venueLevels.filter { isBelowGround($0, names: names) }.sorted(by: >)
        guard let first = below.first, let last = below.last else { return nil }
        return (below.contains(Double(-depth)) ? Double(-depth) : depth == 1 ? first : last, false)
    }

    /// Whether a mapped floor is below the ground. Hong Kong's floor -2 signed "1" isn't.
    static func isBelowGround(_ level: Double, names: [Double: String]) -> Bool {
        level < 0 && (names[level].flatMap(number(onSign:)) ?? 0) < 1
    }

    /// Whether two stated floors can be one where a single floor is mapped: its "Lower Level" may be "Level 1".
    static func canAgree(_ a: Int, _ b: Int) -> Bool { a == b || (min(a, b) == -1 && max(a, b) == 1) }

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
        if floor < 0 {
            return lowerLevel(-floor, venueLevels: venueLevels, names: names)?.level
                ?? level(forStatedFloor: 1, venueLevels: venueLevels, offset: offset, names: names)
        }
        let signed = venueLevels.filter { names[$0].flatMap(number(onSign:)) == floor }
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
        for pair in pairs where pair.stated >= 0 {   // "Lower Level" has no number (`IndoorViewModel.calibratedOffset`)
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

/// What is known of how a venue's mapped floors relate to the floors addresses state, for telling whether a listing and a
/// mapped store can be the same one (#251).
struct FloorNumbering: Sendable {
    var venueLevels: [Double] = []
    /// Level = stated floor + offset, settled by the venue's own places (`StatedFloor.calibratedOffset`) or a check of the
    /// venue (`VenueFloorSigns`). Nil where neither says.
    var offset: Double?
    /// The offset buildings there usually have (`VenueFloorSigns.groundIsOne`). It doesn't rule a floor out on its own (#253):
    /// only once a sign here agrees with it. Until then it only says which of two mapped floors is likelier.
    var assumed: Double?
    /// The floors' own signs (`IndoorFloorNames`).
    var names: [Double: String] = [:]

    static let unknown = FloorNumbering()

    /// The floors with a number on their sign.
    private var signs: [(level: Double, sign: Int)] {
        names.compactMap { level, name in StatedFloor.number(onSign: name).map { (level: level, sign: $0) } }
    }

    /// The offset, unless the signs contradict it (Hong Kong's malls with floors -2 to 2 signed 1 to 5).
    private func agreed(_ offset: Double?) -> Double? {
        offset.flatMap { offset in signs.allSatisfy { Double($0.sign) + offset == $0.level } ? offset : nil }
    }

    private var knownOffset: Double? { agreed(offset ?? (signs.isEmpty ? nil : assumed)) }

    /// The mapped floor an address's floor is. Nil where that isn't known: no sign says it, and there is no offset or the
    /// venue's signs contradict it. Of a "Lower Level" it is known only from its sign, or where nothing is below the ground.
    func level(forStatedFloor floor: Int) -> Double? {
        if floor < 0 {
            guard let lower = StatedFloor.lowerLevel(-floor, venueLevels: venueLevels, names: names) else {
                return venueLevels.isEmpty ? nil : level(forStatedFloor: 1)
            }
            return lower.isSigned ? lower.level : nil
        }
        let signed = signs.filter { $0.sign == floor && venueLevels.contains($0.level) }
        if signed.count == 1 { return signed[0].level }
        return knownOffset.map { Double(floor) + $0 }
    }

    /// Whether a mapped store on `floors` can be the listing whose address states `stated`. On that very floor where the
    /// numbering is known. Otherwise an address's Level 1 is 1 on the map, or 0 where the map counts from there, never 2.
    /// A "Lower Level" is any floor below the ground; or the ground floor, unless the numbering is known and the venue has
    /// floors below it. True when either has no floor.
    func allows(_ floors: [Double], stated: Int?) -> Bool {
        guard let stated, !floors.isEmpty else { return true }
        if let level = level(forStatedFloor: stated) { return floors.contains(level) }
        guard stated < 0 else { return floors.contains { $0 == Double(stated) || (stated > 0 && $0 == Double(stated - 1)) } }
        if floors.contains(where: { StatedFloor.isBelowGround($0, names: names) }) { return true }
        return knownOffset == nil && allows(floors, stated: 1)
    }

    /// Of the floors `allows` accepts, whether these are the likeliest: for choosing between a store's branches on two of them.
    func prefers(_ floors: [Double], stated: Int?) -> Bool {
        guard let stated, !floors.isEmpty else { return true }
        let likely = level(forStatedFloor: stated)
            ?? (stated < 0 ? StatedFloor.lowerLevel(-stated, venueLevels: venueLevels, names: names)?.level
                           : agreed(offset ?? assumed).map { Double(stated) + $0 })
        return likely.map(floors.contains) ?? true
    }
}
