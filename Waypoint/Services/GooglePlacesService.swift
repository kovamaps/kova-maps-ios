import CoreLocation
import Foundation
import Synchronization

enum GooglePlacesError: Error {
    case missingAPIKey
    case noMatch
    case requestFailed(Int)
    /// `GoogleCallGate` said no: a test/debug run, the remote kill switch, or the daily budget.
    case disabled
}

/// The one remaining Google dependency in the app, deliberately scoped as narrowly as possible.
///
/// Everything cheap and high-volume — autocomplete, nearby search, routing, weather — runs on
/// Apple's free on-device APIs (`MKLocalSearch`, `MKDirections`, WeatherKit). But Apple exposes
/// no photos, ratings, reviews, hours or price to third-party apps at any price, so a place card
/// built purely on MapKit is just a name and a phone number. This fills exactly that gap.
///
/// Cost shape: billed once per place card actually opened, not per keystroke, and served from an
/// in-memory cache on repeat opens — which is what keeps this far cheaper than the original
/// all-Google setup, where autocomplete and routing were the real spend.
struct GooglePlacesService: NearbyPlaceSearching {
    /// Requested in one shot because Google bills the Details call by field tier, not per field:
    /// splitting these across two calls would cost more, not less.
    /// The dining and payment fields (`takeout`, `restroom`, `paymentOptions` and the like) already
    /// put this call in Google's top-priced tier, the same one `reviews` and `editorialSummary`
    /// are in. So those two ride along here for nothing, where they used to be a second call at
    /// that same top price on nearly every card opened. Every field is on the proxy's Details
    /// allowlist (kova-web `docs/google-proxy.md`).
    static let detailFields = [
        "id", "displayName", "primaryTypeDisplayName", "formattedAddress",
        "internationalPhoneNumber", "websiteUri", "rating", "userRatingCount",
        "businessStatus", "currentOpeningHours", "photos",
        "location", "priceLevel", "priceRange", "googleMapsUri", "paymentOptions", "goodForChildren",
        "restroom", "outdoorSeating", "servesVegetarianFood", "takeout", "delivery", "dineIn",
        "reviews", "editorialSummary",
    ].joined(separator: ",")

    static let reviewFields = "id,reviews,editorialSummary"

    /// Nearby Search on the Pro SKU only. Rating, rating count, price level and opening hours
    /// are Enterprise fields: asking for any one of them moved every shelf call to Enterprise
    /// ($35/1k, 1k free a month) — November's bill was 4,085 of those. Pro is $32/1k with 5k
    /// free. The shelves show the stars and hours they get (none, now) and the card fetches
    /// them in its one Details call when a place is actually opened. Google's own POPULARITY
    /// ranking still orders the results.
    static let nearbyFields = [
        "places.id", "places.displayName", "places.primaryTypeDisplayName", "places.primaryType",
        "places.photos", "places.formattedAddress", "places.location",
    ].joined(separator: ",")

    private let proxy: GoogleProxy?
    private let session: URLSession
    /// False only for tests that answer from a stubbed `URLProtocol` fixture.
    private let gated: Bool
    /// Tests: runs after a reply was accepted and decoded, right before it's cached.
    private let beforeCaching: (@Sendable () async -> Void)?

    init(proxy: GoogleProxy? = GoogleProxy.shared, session: URLSession = .shared, gated: Bool = true,
         beforeCaching: (@Sendable () async -> Void)? = nil) {
        self.proxy = proxy
        self.session = session
        self.gated = gated
        self.beforeCaching = beforeCaching
    }

    var isConfigured: Bool { proxy != nil }

    private func send(_ route: GoogleProxy.Route, _ kind: GoogleCallGate.Kind) async throws -> Data {
        guard let proxy else { throw GooglePlacesError.missingAPIKey }
        return try await proxy.send(route, kind: kind, gated: gated, session: session)
    }

    /// Reviews and Google's blurb for a place that came without them: one cached by an older
    /// build, or a nearby-search result. A place from `details(placeID:)` already has them, and
    /// this returns at once.
    func reviews(for place: DetailedPlace) async throws -> DetailedPlace {
        guard isConfigured, place.isFromGoogle else { return place }
        if place.reviews != nil || place.editorialSummary != nil { return place }
        guard GoogleProxy.isPlaceID(place.id) else { return place }
        let started = AccountSession.generation
        let data = try await send(.placeDetails(id: place.id, fieldMask: Self.reviewFields), .reviews)
        struct Extra: Decodable { let reviews: [DetailedPlace.Review]?; let editorialSummary: DetailedPlace.LocalizedText? }
        let extra = try JSONDecoder().decode(Extra.self, from: data)
        var merged = place
        // An empty array, not nil, so a place with no reviews isn't asked again next time.
        merged.reviews = extra.reviews ?? []
        merged.editorialSummary = extra.editorialSummary
        await beforeCaching?()
        // Nearby lacks the Maps URI. Its reviews can be displayed, but the sparse
        // record must never seed the details cache or replace another card’s retry.
        if place.googleMapsUri != nil {
            await DetailsCache.store(merged, forKey: nil, since: started)
        }
        try GoogleProxy.stillSameAccount(since: started)
        return merged
    }

    /// Resolves a MapKit search result to Google's richer record: a cheap id-only Text Search to
    /// match the place, then one Details call for the content MapKit can't provide.
    func details(name: String, coordinate: CLLocationCoordinate2D) async throws -> DetailedPlace {
        guard isConfigured else { throw GooglePlacesError.missingAPIKey }

        let key = DetailsCache.lookupKey(name: name, coordinate: coordinate)
        let started = AccountSession.generation
        // A match cached by an older, looser rule is checked again, not trusted, and dropped:
        // kept, it would send every later open (once a miss expires) back to Google.
        if let cached = await DetailsCache.place(forKey: key) {
            try GoogleProxy.stillSameAccount(since: started)
            if Self.resolved(cached, matches: name, near: coordinate) { return cached }
            // Offline it's the only copy there is, and nothing could replace it: kept, not trusted.
            if NetworkMonitor.isOffline { throw GooglePlacesError.noMatch }
            // Its by-id copy too: the fresh lookup's Details would otherwise be served the same
            // stale record, fail again, and be remembered as a miss for a day.
            await DetailsCache.remove(forKey: key, id: cached.id)
        }
        // Already paid to learn Google has nothing that matches here: reopening asks nothing.
        if await Self.knownNoMatch(key) { throw GooglePlacesError.noMatch }
        // The same card asked for twice at once (a tap and a prefetch, a card reopened while its
        // lookup is out): one billed Text Search and Details between them. Shared within one
        // account only, like `details(placeID:)`.
        let shared = "\(started)|\(key)"
        let place = try await Self.lookups.run(shared) { [self] in
            // Checked again inside the shared work: a lookup of the same place may have finished
            // (and stored its answer) between this caller's check above and its joining.
            if let cached = await DetailsCache.place(forKey: key), Self.resolved(cached, matches: name, near: coordinate) {
                return cached
            }
            if await Self.knownNoMatch(key) { throw GooglePlacesError.noMatch }
            return try await lookUp(name: name, coordinate: coordinate, key: key, shared: shared, started: started)
        }
        try GoogleProxy.stillSameAccount(since: started)
        return place
    }

    /// Lookups out now, by account generation and `DetailsCache.lookupKey`.
    static let lookups = InFlight<DetailedPlace>()

    /// The billed half of `details(name:coordinate:)`. `shared`: its key in `lookups`.
    private func lookUp(name: String, coordinate: CLLocationCoordinate2D, key: String, shared: String,
                        started: Int) async throws -> DetailedPlace {
        // Every card that asked has already closed: nothing to buy, Text Search or Details.
        guard await Self.lookups.callers(shared) > 0 else { throw CancellationError() }
        // A Text Search already paid for this card (it closed before its Details): straight on.
        if let placeID = await Self.matchedIDs.value(forKey: key) {
            return try await finish(placeID: placeID, name: name, coordinate: coordinate, key: key, started: started)
        }
        // id only: this call exists purely to turn a name+coordinate into a place ID, so asking
        // for any other field here would be billed for nothing.
        let data = try await send(.textSearch(query: name, bias: coordinate, radius: 200, fieldMask: "places.id"), .textSearch)
        guard let placeID = try JSONDecoder().decode(TextSearchResponse.self, from: data).places?.first?.id else {
            Self.rememberNoMatch(key, since: started)
            // Checked: Google has nothing here. The list row's photo lookup won't guess one.
            await PlaceIDStore.shared.remember(nil, name: name, latitude: coordinate.latitude, longitude: coordinate.longitude,
                                               since: started)
            throw GooglePlacesError.noMatch
        }

        // Kept, so reopening the card doesn't pay for this Text Search again.
        await Self.matchedIDs.store(placeID, forKey: key, since: started)
        // Every card that asked has closed: the Text Search is paid, but the Details call needn't be.
        guard await Self.lookups.callers(shared) > 0 else { throw CancellationError() }
        return try await finish(placeID: placeID, name: name, coordinate: coordinate, key: key, started: started)
    }

    /// Text Search answers by lookup key (place ids may be kept indefinitely).
    static let matchedIDs = DiskCache<String>(name: "details-ids-v1", ttl: 30 * 86_400, accountBound: true)

    /// The Details half of a lookup: the place for `placeID`, if it is the one asked for.
    private func finish(placeID: String, name: String, coordinate: CLLocationCoordinate2D, key: String,
                        started: Int) async throws -> DetailedPlace {
        let place = try await details(placeID: placeID)
        guard Self.resolved(place, matches: name, near: coordinate) else {
            // Not the place: the kept id would only buy the same answer again.
            await Self.matchedIDs.remove(forKey: key)
            Self.rememberNoMatch(key, since: started)
            await PlaceIDStore.shared.remember(nil, name: name, latitude: coordinate.latitude, longitude: coordinate.longitude,
                                               since: started)
            throw GooglePlacesError.noMatch
        }
        await beforeCaching?()
        await DetailsCache.store(place, forKey: key, since: started)
        try GoogleProxy.stillSameAccount(since: started)
        // Lets this row's list photo find its place without another lookup (place ids may be
        // kept indefinitely).
        await PlaceIDStore.shared.remember(place.id, photoName: place.photos?.first?.name, name: name,
                                           latitude: coordinate.latitude, longitude: coordinate.longitude, since: started)
        return place
    }

    /// The language Details names come back in: the phone's, as the map's names are. Google's
    /// default can be another language's name ("Mexico City Metropolitan Cathedral" for
    /// "Catedral Metropolitana"), which the name check would then turn down after the call was
    /// paid for. Nil or empty: Google's default. Pure, for tests.
    static func detailsLanguage(_ preferred: String? = Locale.preferredLanguages.first) -> String? {
        guard let preferred, !preferred.isEmpty else { return nil }
        return preferred
    }

    /// Lookups that found no matching place: each cost a Text Search (and maybe a Details call),
    /// and reopening the same card would pay for the same answer. Kept in memory, and on disk so
    /// a relaunch doesn't pay again either (`noMatchStore`). Both belong to the account open when
    /// the lookup ran: the next person on the phone neither inherits nor reads them.
    private static let noMatches = Mutex<[String: (at: Date, account: Int)]>([:])
    private static let noMatchStore = DiskCache<Date>(name: "details-misses-v1", ttl: noMatchLifetime, accountBound: true)
    /// How long a miss is believed.
    static let noMatchLifetime: TimeInterval = 86_400

    /// Whether a lookup of `key` found nothing within `noMatchLifetime`, this session or an
    /// earlier one.
    static func knownNoMatch(_ key: String, now: Date = Date()) async -> Bool {
        if remembersNoMatch(key, now: now) { return true }
        let account = AccountSession.generation
        guard let at = await noMatchStore.value(forKey: key), now.timeIntervalSince(at) < noMatchLifetime,
              AccountSession.generation == account else { return false }
        noMatches.withLock { $0[key] = (at, account) }
        return true
    }

    static func remembersNoMatch(_ key: String, now: Date = Date()) -> Bool {
        let account = AccountSession.generation
        return noMatches.withLock { misses in
            guard let miss = misses[key] else { return false }
            if miss.account == account, now.timeIntervalSince(miss.at) < noMatchLifetime { return true }
            misses[key] = nil
            return false
        }
    }

    /// `since`: the account generation the lookup ran under; nothing is kept once it changed.
    static func rememberNoMatch(_ key: String, now: Date = Date(), since generation: Int = AccountSession.generation) {
        guard AccountSession.generation == generation else { return }
        noMatches.withLock { $0[key] = (now, generation) }
        Task { await noMatchStore.store(now, forKey: key, since: generation) }
    }

    /// The card's cached match for a MapKit result, if one was opened. No network.
    static func cachedCardPlace(name: String, coordinate: CLLocationCoordinate2D) async -> DetailedPlace? {
        await DetailsCache.place(forKey: DetailsCache.lookupKey(name: name, coordinate: coordinate))
    }

    /// Text Search matches on a name string, so "Starbucks" or "Duane Reade" can resolve to the
    /// branch down the block, and a MapKit result with no Google counterpart can resolve to some
    /// unrelated business that merely sits nearby. The check happens here, against the Details
    /// response, rather than by asking Text Search for the name and location up front: those
    /// fields would move that call off the free id-only tier, while Details already carries both.
    ///
    /// Nearby wins on either signal. Google and MapKit disagree about names constantly
    /// ("Dunkin'" vs "Dunkin' Donuts", "McDonald's" vs "McDonalds"), and they disagree about
    /// where a large venue's centre is, so demanding both would reject good matches.
    static func resolved(_ place: DetailedPlace,
                         matches name: String,
                         near coordinate: CLLocationCoordinate2D) -> Bool {
        let foundName = place.displayName?.text ?? ""
        // A candidate with no name can't be told from the business next door.
        guard !normalized(foundName).isEmpty else { return false }
        // Nowhere to check it against: only the whole name agreeing carries it, never one
        // shared word ("Joe's Pizza" is not "Joe's Shanghai").
        guard let found = place.coordinate else { return namesAgree(foundName, name) }
        let metres = CLLocation(latitude: found.latitude, longitude: found.longitude)
            .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
        // A campus, park or stadium can put its map pin a long way from Google's centre point —
        // City College's sit ~400m apart. A long, specific name still carries the match out to a
        // kilometre; a short one ("Starbucks") is too likely to be another branch.
        if metres > 1_000 { return false }
        if metres > 250 {
            return isDistinctive(name) && namesAgree(place.displayName?.text ?? "", name)
        }
        // Right there, a shared word is enough ("Dunkin'" for "Dunkin Donuts"), but not nothing:
        // the pharmacy next door is no match for a bank, however close.
        // On the spot, two names that can't share a word still agree: one in another script
        // ("東京タワー" for "Tokyo Tower"), or a short brand leading the other ("BP Gas Station").
        if metres <= 30, differentScripts(foundName, name) || shortNameLeads(foundName, name) { return true }
        if metres <= 75 { return namesAgree(place.displayName?.text ?? "", name) || shareAWord(place.displayName?.text ?? "", name) }
        return namesAgree(place.displayName?.text ?? "", name)
    }

    /// One name is written in Latin letters and the other has none. Pure, for tests.
    static func differentScripts(_ a: String, _ b: String) -> Bool {
        // Accents folded first: "Musée" is Latin, not another script.
        let a = a.folding(options: .diacriticInsensitive, locale: nil)
        let b = b.folding(options: .diacriticInsensitive, locale: nil)
        func latin(_ s: String) -> Bool { s.unicodeScalars.contains { $0.isASCII && CharacterSet.letters.contains($0) } }
        func other(_ s: String) -> Bool { s.unicodeScalars.contains { !$0.isASCII && CharacterSet.letters.contains($0) } }
        return (latin(a) && !other(a) && other(b) && !latin(b)) || (latin(b) && !other(b) && other(a) && !latin(a))
    }

    /// A name of three characters or fewer ("BP", "76") is the other's first whole word.
    static func shortNameLeads(_ a: String, _ b: String) -> Bool {
        let left = wordList(a), right = wordList(b)
        guard let first = left.first, let other = right.first else { return false }
        if left.count == 1, first.count <= 3, first == other { return true }
        if right.count == 1, other.count <= 3, first == other { return true }
        return false
    }

    /// Long enough that two different places nearby are unlikely to share it.
    private static func isDistinctive(_ name: String) -> Bool {
        normalized(name).count >= 14
    }

    /// One name is the other, or all of the other in whole words, in order ("Dunkin" in
    /// "Dunkin Donuts"), never part of a word: "Bar" is not in "Barclays Center".
    static func namesAgree(_ a: String, _ b: String) -> Bool {
        let left = normalized(a), right = normalized(b)
        guard !left.isEmpty, !right.isEmpty else { return false }
        if left == right { return true }
        // A short Latin name ("Bar", "Gap") is a word in too many others; two characters of
        // Chinese or Japanese can already be a name.
        func longEnough(_ name: String) -> Bool {
            name.count >= 3 || (name.count == 2 && name.unicodeScalars.contains { !$0.isASCII })
        }
        guard longEnough(left), longEnough(right) else { return false }
        let leftWords = wordList(a), rightWords = wordList(b)
        // Written without spaces (Chinese, Japanese, Thai): the whole name is one "word", and a
        // name inside another is as close as words get.
        if leftWords.count == 1, rightWords.count == 1,
           left.unicodeScalars.contains(where: { !$0.isASCII }) || right.unicodeScalars.contains(where: { !$0.isASCII }) {
            return left.contains(right) || right.contains(left)
        }
        return contains(leftWords, run: rightWords) || contains(rightWords, run: leftWords)
    }

    /// The name's words in order, apostrophes dropped ("Joe's" is "joes", as "Joes" is).
    private static func wordList(_ value: String) -> [String] {
        value.lowercased()
            .folding(options: [.diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Whether some run of whole words in `words`, written together, is `run` written together:
    /// "Fed Ex" in "FedEx Office", "Wal-Mart" in "Walmart Supercenter". Never part of a word.
    private static func contains(_ words: [String], run: [String]) -> Bool {
        let target = run.joined()
        guard !target.isEmpty else { return false }
        for start in words.indices {
            var joined = ""
            for word in words[start...] {
                joined += word
                if joined == target { return true }
                if joined.count >= target.count || !target.hasPrefix(joined) { break }
            }
        }
        return false
    }

    /// Whether two names share a word that says something: not a word every city's place names
    /// are full of. Acronyms count ("BAM", "MoMA"), and so do names in scripts written without
    /// spaces, where the whole name is one word and two characters can already be one.
    static func shareAWord(_ a: String, _ b: String) -> Bool {
        let common = words(a)
        return !common.isEmpty && !common.isDisjoint(with: words(b))
    }

    /// Words too common in place names, anywhere, to say two are the same place: "Union Square
    /// Cafe" is not the Union Square Barnes & Noble across the street.
    static let genericWords: Set<String> = [
        "the", "and", "of", "at", "on", "in", "by", "for", "inc", "llc", "ltd", "co", "corp",
        "union", "square", "street", "st", "avenue", "ave", "road", "rd", "boulevard", "blvd",
        "lane", "way", "drive", "park", "plaza", "place", "court", "center", "centre", "mall",
        "station", "terminal", "market", "store", "shop", "shops", "cafe", "restaurant", "bar",
        "grill", "kitchen", "deli", "pizza", "coffee", "bakery", "bank", "atm", "hotel", "inn",
        "school", "church", "hospital", "clinic", "pharmacy", "office", "building", "tower",
        "house", "hall", "north", "south", "east", "west", "main", "city", "downtown", "midtown",
        "uptown", "old", "new", "great", "little", "big", "first", "1st",
    ]

    private static func words(_ value: String) -> Set<String> {
        // As `wordList` splits them: "Joe's" is "joes" here too, not "joe" and "s".
        Set(wordList(value)
            .filter { word in
                guard !genericWords.contains(word) else { return false }
                // Latin words of two letters are mostly "of" and "st"; elsewhere two characters
                // can be a whole name.
                return word.count >= 3 || (word.count == 2 && word.unicodeScalars.contains { !$0.isASCII })
            })
    }

    private static func normalized(_ value: String) -> String {
        wordList(value).joined()
    }

    func details(placeID: String) async throws -> DetailedPlace {
        guard isConfigured else { throw GooglePlacesError.missingAPIKey }
        let started = AccountSession.generation
        if let cached = await DetailsCache.place(forID: placeID) {
            try GoogleProxy.stillSameAccount(since: started)
            return cached
        }
        guard GoogleProxy.isPlaceID(placeID) else { throw URLError(.badURL) }

        // Two views asking for the same place at the same moment share one billed request, only
        // within one account: a lookup started before an account change is never shared with,
        // or handed to, a caller after it.
        let place = try await Self.detailsInFlight.run("\(started)|\(placeID)") { [self] in
            let data = try await send(.placeDetails(id: placeID, fieldMask: Self.detailFields,
                                                    languageCode: Self.detailsLanguage()), .details)
            // DetailedPlace's Codable keys already mirror the Places v1 JSON exactly, so the
            // reply decodes straight into the model the place card is built against.
            var place = try JSONDecoder().decode(DetailedPlace.self, from: data)
            // An empty array, not nil, so a place with no reviews isn't asked for them again.
            place.reviews = place.reviews ?? []
            // `send` dropped a reply from before an account change; this catches one that
            // changes while the reply is decoded or the write waits for the cache.
            await beforeCaching?()
            await DetailsCache.store(place, forKey: nil, since: started)
            return place
        }
        try GoogleProxy.stillSameAccount(since: started)
        return place
    }

    private static let detailsInFlight = InFlight<DetailedPlace>()
    private static let nearbyInFlight = InFlight<[DetailedPlace]>()

    /// Nearby Search (New) for the discovery shelves, ranked by Google's own popularity signal.
    /// This is the one call that makes those shelves look like Apple's — it's the only source of
    /// photos for places the user hasn't opened yet.
    ///
    /// Kept deliberately cheap: it only fires when the search sheet is opened (never per
    /// keystroke), asks for a single page, and is cached per rounded location.
    /// - Parameter primaryTypesOnly: `includedTypes` matches any place that merely *carries* one
    ///   of the types, which is why a "cafe" search returns bookshops and clothing stores that
    ///   happen to have a coffee counter. `includedPrimaryTypes` restricts to places whose main
    ///   business is that type — what a themed guide needs.
    func searchNearby(
        includedTypes: [String],
        coordinate: CLLocationCoordinate2D,
        radius: Double = 2000,
        maxResults: Int = 8,
        primaryTypesOnly: Bool = false,
        /// Set for results that don't meaningfully change day to day, so they cache for a week
        /// instead of a couple of hours.
        longLived: Bool = false
    ) async throws -> [DetailedPlace] {
        guard isConfigured else { throw GooglePlacesError.missingAPIKey }

        let key = NearbyCache.key(
            includedTypes: includedTypes,
            coordinate: coordinate,
            radius: radius,
            maxResults: maxResults,
            primaryTypesOnly: primaryTypesOnly
        )
        let started = AccountSession.generation
        if let cached = await NearbyCache.places(forKey: key, longLived: longLived) {
            try GoogleProxy.stillSameAccount(since: started)
            return cached
        }

        let route = GoogleProxy.Route.nearby(types: includedTypes, center: coordinate, radius: radius,
                                             maxResults: maxResults, primaryTypesOnly: primaryTypesOnly,
                                             fieldMask: Self.nearbyFields)
        // A shelf asked to load twice before its first answer is back (the search sheet and the
        // home screen both ask) shares that one billed search.
        // Shared within one account only, like `details(placeID:)`.
        let places = try await Self.nearbyInFlight.run("\(started)|\(key)|\(longLived)") { [self] in
            let data = try await send(route, .nearby)
            let places = try JSONDecoder().decode(SearchResponse.self, from: data).places ?? []
            await beforeCaching?()
            await NearbyCache.store(places, forKey: key, longLived: longLived, since: started)
            return places
        }
        try GoogleProxy.stillSameAccount(since: started)
        return places
    }

    /// Deliberately unauthenticated: this returns the photo's address on Kova's proxy, not a
    /// request for it. The headers go on at fetch time in `GooglePhotoLoader`, because a URL
    /// built here gets passed through view models, cached by absolute string, and generally
    /// handled like a plain identifier — none of which a credential should be along for.
    func photoURL(photoName: String, maxWidthPx: Int = 800) -> URL? {
        proxy?.photoURL(photoName: photoName, maxWidth: Self.photoWidth(for: maxWidthPx))
    }

    /// The width actually asked of Google. Every distinct width is a separately billed photo and a
    /// separate cache entry, and the app's views ask for nine different ones; three sizes cover
    /// them all, so a photo seen as a thumbnail, a card and full screen is paid for at most three
    /// times instead of once per view.
    static func photoWidth(for wanted: Int) -> Int {
        photoWidths.first { wanted <= $0 } ?? photoWidths[photoWidths.count - 1]
    }

    static let photoWidths = [400, 800, 1600]

    /// Google's `{ places: [...] }`, passed through by the proxy.
    private struct SearchResponse: Decodable {
        let places: [DetailedPlace]?
    }

    private struct TextSearchResponse: Decodable {
        struct Place: Decodable { let id: String }
        let places: [Place]?
    }
}

/// Lets callers that want the same thing at the same moment share one request: the first starts
/// it, the rest wait for its answer. Nothing is kept once it finishes; that is the caches' job.
actor InFlight<Value: Sendable> {
    private var running: [String: (task: Task<Value, Error>, callers: Int)] = [:]

    /// Callers sharing the work running for `key` (tests).
    func callers(_ key: String) -> Int { running[key]?.callers ?? 0 }

    func run(_ key: String, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        if let entry = running[key] {
            running[key]?.callers += 1
            return try await wait(entry.task, key: key)
        }
        let task = Task { try await work() }
        running[key] = (task, 1)
        defer { if running[key]?.task == task { running[key] = nil } }
        return try await wait(task, key: key)
    }

    /// The work's answer. A caller cancelled meanwhile (its card closed) stops counting as one,
    /// so the work can tell nobody wants its answer any more (`callers`); it still waits, as the
    /// work isn't its alone to stop.
    private func wait(_ task: Task<Value, Error>, key: String) async throws -> Value {
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.leave(key, task) }
        }
    }

    private func leave(_ key: String, _ task: Task<Value, Error>) {
        guard running[key]?.task == task else { return }
        running[key]?.callers -= 1
    }
}

/// Reopening the same place — a favorite, a recent, the same search result twice — costs zero
/// extra Details calls within the TTL. This is the main thing keeping the hybrid bill small.
/// Place details, persisted across launches — see `DiskCache`.
private enum DetailsCache {
    /// 6 hours: long enough that reopening the same place all day is free, short enough that
    /// ratings and opening hours don't drift far.
    private static let store = DiskCache<DetailedPlace>(name: "details-v2", ttl: 6 * 3600, accountBound: true)
    private static let byIDStore = DiskCache<DetailedPlace>(name: "details-by-id-v2", ttl: 6 * 3600, accountBound: true)

    /// With no network there is nothing to refresh from, so an expired card is served rather
    /// than dropped — see `DiskCache.value(forKey:allowingStale:)`.
    static func place(forKey key: String) async -> DetailedPlace? {
        await store.value(forKey: key, allowingStale: NetworkMonitor.isOffline)
    }

    static func place(forID id: String) async -> DetailedPlace? {
        await byIDStore.value(forKey: id, allowingStale: NetworkMonitor.isOffline)
    }

    static func store(_ place: DetailedPlace, forKey key: String?, since generation: Int) async {
        await byIDStore.store(place, forKey: place.id, since: generation)
        if let key { await store.store(place, forKey: key, since: generation) }
    }

    static func remove(forKey key: String, id: String) async {
        await store.remove(forKey: key)
        await byIDStore.remove(forKey: id)
    }

    /// Name + coordinate rounded to ~11m, matching the Text Search bias radius, so two lookups of
    /// the same real-world place land on one cache key.
    static func lookupKey(name: String, coordinate: CLLocationCoordinate2D) -> String {
        let lat = (coordinate.latitude * 10_000).rounded() / 10_000
        let lng = (coordinate.longitude * 10_000).rounded() / 10_000
        return "\(name.lowercased())|\(lat)|\(lng)"
    }
}

/// Nearby results, persisted across launches. Guide and city-guide shelves are the bulk of the
/// billed Nearby Search volume and their contents barely move hour to hour, so 2 hours keeps a
/// relaunch free without letting open/closed state drift badly.
private enum NearbyCache {
    private static let store = DiskCache<[DetailedPlace]>(name: "nearby", ttl: 2 * 3600, accountBound: true)
    /// City guides search fixed city-centre coordinates for landmarks and museums — that answer
    /// is the same next week. Re-billing 6 searches every 2 hours for it was pure waste.
    private static let longLivedStore = DiskCache<[DetailedPlace]>(name: "nearby-longlived", ttl: 7 * 24 * 3600, accountBound: true)

    static func places(forKey key: String, longLived: Bool) async -> [DetailedPlace]? {
        await (longLived ? longLivedStore : store)
            .value(forKey: key, allowingStale: NetworkMonitor.isOffline)
    }

    static func store(_ places: [DetailedPlace], forKey key: String, longLived: Bool, since generation: Int) async {
        await (longLived ? longLivedStore : store).store(places, forKey: key, since: generation)
    }

    /// Coordinate rounded to ~1km: the search radius already spans multiple km, so finer
    /// precision would only fragment the cache and cause redundant billed calls.
    static func key(
        includedTypes: [String],
        coordinate: CLLocationCoordinate2D,
        radius: Double,
        maxResults: Int,
        primaryTypesOnly: Bool
    ) -> String {
        let lat = (coordinate.latitude * 100).rounded() / 100
        let lng = (coordinate.longitude * 100).rounded() / 100
        // `maxResults` belongs in the key: without it a caller asking for 20 could be served a
        // cached 8-result answer stored by a different caller with the same type and radius, and
        // silently show a short list it had no way to tell was truncated.
        return "\(includedTypes.joined(separator: ","))|\(lat)|\(lng)|\(Int(radius))|\(maxResults)|\(primaryTypesOnly)"
    }
}
