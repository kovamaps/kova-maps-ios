import SwiftUI
import Synchronization

/// Infers a category glyph/tint from a place's name text.
///
/// MapKit's live search completions (`MKLocalSearchCompletion`) only expose a title and
/// subtitle — no category field — so this can't be a verified lookup. It's a best-effort
/// keyword match against common chain/category names, close enough for a visual cue in
/// the suggestions list without claiming more precision than the data actually supports.
enum PlaceCategoryIcon {
    private static let rules: [(keywords: [String], symbol: String, color: Color)] = [
        (["gym", "fitness", "yoga"], "figure.run", .pink),
        (["mcdonald", "burger", "wendy", "kfc", "taco bell", "chick-fil-a", "pizza", "restaurant",
          "grill", "kitchen", "diner", "bbq", "sushi", "chipotle", "subway", "deli"], "fork.knife", .orange),
        (["starbucks", "coffee", "cafe", "café", "espresso", "dunkin"], "cup.and.saucer.fill", .brown),
        (["shell", "chevron", "exxon", "mobil", "bp ", "gas station", "76 ", "arco"], "fuelpump.fill", .blue),
        (["hotel", "inn", "motel", "resort", "suites"], "bed.double.fill", .purple),
        (["hospital", "medical", "clinic", "urgent care", "pharmacy", "cvs", "walgreens"], "cross.case.fill", .red),
        (["bank", "credit union", "atm", "chase", "wells fargo"], "banknote.fill", .green),
        (["school", "university", "college", "academy", "campus", "ccny", "cuny", "nyu", "suny"],
         "graduationcap.fill", .brown),
        (["park", "playground", "trail", "garden"], "tree.fill", .green),
        (["grocery", "market", "supermarket", "walmart", "target", "costco", "trader joe", "whole foods"], "cart.fill", .yellow),
        (["airport"], "airplane", .cyan),
        (["bar", "pub", "lounge", "brewery", "tavern"], "wineglass.fill", .purple),
        (["theater", "theatre", "cinema", "movie"], "film.fill", .indigo),
    ]

    /// Apple gives Home and Work their own glyph and tint. These match the *whole* title rather
    /// than a substring, because "Home Depot" and "Workshop" are not your house and your office.
    private static let labelRules: [(titles: Set<String>, symbol: String, color: Color)] = [
        (["home", "my home", "house"], "house.fill", Color(red: 0.32, green: 0.74, blue: 0.93)),
        (["work", "my work", "office"], "briefcase.fill", .blue),
        (["school", "my school"], "graduationcap.fill", .brown),
        (["gym", "my gym"], "figure.run", .pink),
    ]

    static func icon(for text: String) -> (symbol: String, color: Color) {
        let lowercased = text.lowercased()
        let trimmed = lowercased.trimmingCharacters(in: .whitespacesAndNewlines)
        for rule in labelRules where rule.titles.contains(trimmed) {
            return (rule.symbol, rule.color)
        }
        for rule in rules where rule.keywords.contains(where: lowercased.contains) {
            return (rule.symbol, rule.color)
        }
        // Apple's unmatched favourite is a white pin on their pink, not a grey disc. A saved
        // address like "77 Varet St" matches nothing here, so grey was what most of the row
        // actually rendered as — a row of identical placeholders.
        return ("mappin", Color(red: 0.91, green: 0.28, blue: 0.41))
    }

    /// The default tint for `text` as `#RRGGBB`, in light and in dark mode, each at normal and
    /// at increased contrast: a system colour (`.blue`, `.brown`) resolves to a different hex in
    /// each, so a favorite whose colour was saved without the person picking one holds any.
    /// Cached per text (`defaultColorHexCache`): the guest import's `kept` and `conflicting` ask
    /// it for every pair of favorites, and each answer resolves four trait collections.
    static func defaultColorHexes(for text: String) -> Set<String> {
        if let cached = defaultColorHexCache.withLock({ $0[text] }) { return cached }
        let hexes = resolvedDefaultColorHexes(for: text)
        defaultColorHexCache.withLock { cache in
            // A favorite list's titles: small, but never let it grow without bound.
            if cache.count >= 512 { cache.removeAll() }
            cache[text] = hexes
        }
        return hexes
    }

    /// `defaultColorHexes` answers by text, safe from any thread.
    private static let defaultColorHexCache = Mutex<[String: Set<String>]>([:])

    private static func resolvedDefaultColorHexes(for text: String) -> Set<String> {
        let color = UIColor(icon(for: text).color)
        var hexes = Set<String>()
        for style in [UIUserInterfaceStyle.light, .dark] {
            for contrast in [UIAccessibilityContrast.normal, .high] {
                let traits = UITraitCollection(traitsFrom: [
                    UITraitCollection(userInterfaceStyle: style),
                    UITraitCollection(accessibilityContrast: contrast),
                ])
                hexes.insert(color.resolvedColor(with: traits).hexString)
            }
        }
        return hexes
    }

    /// Whether `hex` is only `text`'s default tint (`defaultColorHexes`), in any appearance.
    static func isDefaultColor(_ hex: String, for text: String) -> Bool {
        let normalized = "#" + hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")).uppercased()
        return defaultColorHexes(for: text).contains(normalized)
    }
}

extension FavoritePlace {
    /// The glyph a favorite with no emoji is drawn with: Home's or Work's, else its shown name's.
    var defaultSymbol: String { role?.symbol ?? PlaceCategoryIcon.icon(for: displayTitle).symbol }

    /// The tint a favorite with no colour of its own is drawn in: blue for Home and Work, else
    /// its shown name's default. The home row, the Saved list and the edit sheet all start from
    /// this, so the sheet opens on the colour the person sees.
    var defaultTint: Color { role == nil ? PlaceCategoryIcon.icon(for: displayTitle).color : .blue }

    /// The tint a favorite is drawn in: the colour it was given, else `defaultTint`.
    var tint: Color { Color(hex: colorHex) ?? defaultTint }
}
