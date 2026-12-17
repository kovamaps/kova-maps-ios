import CoreLocation
import MapKit
import Observation
import Synchronization

/// Countries where warning a driver about speed cameras or police speed checks is against the
/// law, and the coarse outlines used to tell whether a fix might be in one.
///
/// Fixed, red-light and average-speed camera warnings and reported speed traps
/// (`CameraAlertGroup.enforcement`) are switched off and hidden in these countries, whatever
/// the Speed Camera Alerts setting says. Tolls and traffic webcams are unaffected.
///
/// Sources. Where a country's law clearly bans detectors but its treatment of GPS or app
/// warnings is disputed, the country is listed anyway: a missed warning costs a driver
/// nothing, an unlawful one can cost them a fine and points. Have the list checked by counsel
/// before each release that adds a market.
/// - FR: Code de la route, art. R413-15 (décret n° 2012-3 of 3 January 2012) bans any device or
///   product that warns of the position of speed-enforcement equipment (€1,500 fine, 6 points).
///   Apps there may only show "danger zones". Applies in the overseas departments too.
/// - DE: Straßenverkehrs-Ordnung § 23 Abs. 1c bans operating, or carrying ready to use, a device
///   that shows or disrupts traffic-enforcement measures, apps on a phone included (OLG
///   Karlsruhe, 7 Feb 2023, 2 ORbs 35 Ss 9/23, applies it to a passenger's phone the driver uses).
/// - CH: Strassenverkehrsgesetz art. 98a (Via sicura, 2013) bans warning of traffic controls,
///   including camera-warning functions in navigation devices and phone apps; the federal
///   customs office (BAZG) also bans carrying or using radar warning devices.
/// - AT: Kraftfahrgesetz 1967 § 98a bans radar warning devices; whether a camera database in an
///   app is covered is disputed, so it is treated as banned.
/// - BE, LU, SK, TR, CY, BA: national traffic rules ban radar warning devices, and the
///   Institute for European Traffic Law (ietl.net, "Radar warning apps in road traffic: ban
///   with backdoors") lists them among the countries that prohibit their use; app warnings
///   are unsettled or also covered, so they are treated as banned.
enum CameraWarningLaw {
    /// ISO 3166-1 alpha-2 codes. France's overseas departments (GP, MQ, GF, RE, YT) are their own
    /// codes to Apple's geocoder but follow the Code de la route.
    static let bannedCountries: Set<String> = [
        "FR", "GP", "MQ", "GF", "RE", "YT",
        "DE", "CH", "AT", "BE", "LU", "SK", "TR", "CY", "BA",
    ]

    static func forbidsWarnings(inCountry code: String?) -> Bool {
        guard let code else { return false }
        return bannedCountries.contains(code.uppercased())
    }

    /// A generous rectangle around a banned country (or department). Rectangles overlap the
    /// neighbours, so "inside one" only means "might be there"; the geocoder settles it.
    struct Box: Sendable {
        let country: String
        let south: Double, north: Double, west: Double, east: Double

        func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
            (south...north).contains(coordinate.latitude) && (west...east).contains(coordinate.longitude)
        }
    }

    static let boxes: [Box] = [
        Box(country: "FR", south: 41.3, north: 51.15, west: -5.2, east: 9.6),  // with Corsica
        Box(country: "GP", south: 15.8, north: 16.55, west: -61.85, east: -60.95),
        Box(country: "MQ", south: 14.35, north: 14.9, west: -61.25, east: -60.8),
        Box(country: "GF", south: 2.1, north: 5.8, west: -54.65, east: -51.6),
        Box(country: "RE", south: -21.4, north: -20.85, west: 55.2, east: 55.85),
        Box(country: "YT", south: -13.05, north: -12.6, west: 45.0, east: 45.3),
        Box(country: "DE", south: 47.25, north: 55.1, west: 5.85, east: 15.05),
        Box(country: "CH", south: 45.8, north: 47.85, west: 5.95, east: 10.5),
        Box(country: "AT", south: 46.35, north: 49.05, west: 9.5, east: 17.2),
        Box(country: "BE", south: 49.45, north: 51.55, west: 2.5, east: 6.45),
        Box(country: "LU", south: 49.4, north: 50.2, west: 5.7, east: 6.55),
        Box(country: "SK", south: 47.7, north: 49.65, west: 16.8, east: 22.6),
        Box(country: "TR", south: 35.8, north: 42.15, west: 25.6, east: 44.85),
        Box(country: "CY", south: 34.5, north: 35.75, west: 32.2, east: 34.65),
        Box(country: "BA", south: 42.55, north: 45.3, west: 15.7, east: 19.65),
    ]

    /// Whether the coordinate falls inside any banned country's rectangle.
    static func mightBeInBannedCountry(_ coordinate: CLLocationCoordinate2D) -> Bool {
        boxes.contains { $0.contains(coordinate) }
    }

    /// How far a reverse-geocoded answer is trusted from where it was asked. Lopsided on purpose:
    /// "warnings are banned here" holds for 2 km, "allowed here" for 1 km, so a car crossing
    /// from the Netherlands into Germany loses warnings within a kilometre at most. Answers are
    /// renewed every `relookupMetres` (at most every `minimumLookupInterval`), so on a motorway
    /// a fresh "allowed" answer arrives well before the last one runs out.
    static let banningAnswerReachMetres: CLLocationDistance = 2_000
    static let allowingAnswerReachMetres: CLLocationDistance = 1_000
    /// Distance from the last answer after which a new one is asked for.
    static let relookupMetres: CLLocationDistance = 300

    static func reach(of answer: Answer) -> CLLocationDistance {
        forbidsWarnings(inCountry: answer.country) ? banningAnswerReachMetres : allowingAnswerReachMetres
    }

    /// A geocoded country and where it was asked for.
    struct Answer: Equatable, Sendable {
        let country: String?
        let latitude: Double
        let longitude: Double

        var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
    }

    /// Whether enforcement warnings may be given at this fix.
    ///
    /// - A geocoded answer within its reach of the fix decides (`reach(of:)`).
    /// - Otherwise the rectangles decide, cautiously: inside any banned country's rectangle
    ///   means no warnings until the geocoder says which country it is (offline near a border
    ///   with Germany, say, warnings stay off).
    /// - With no fix at all, the device's own region decides (Settings → General → Language &
    ///   Region), never the App Store storefront.
    static func allowsWarnings(at coordinate: CLLocationCoordinate2D?, answer: Answer?, deviceRegion: String?) -> Bool {
        guard let coordinate, CLLocationCoordinate2DIsValid(coordinate) else {
            return !forbidsWarnings(inCountry: deviceRegion)
        }
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        if let answer, answer.location.distance(from: here) <= reach(of: answer) {
            return !forbidsWarnings(inCountry: answer.country)
        }
        return !mightBeInBannedCountry(coordinate)
    }
}

/// Where the phone is, as far as camera-warning law cares: kept current from the location fixes
/// the map and CarPlay already receive, with a reverse geocode now and then.
@Observable
@MainActor
final class CameraWarningRegion {
    static let shared = CameraWarningRegion(mirrorsGlobal: true)

    /// The same answer for code that isn't on the main actor (`Preferences.alerts(for:)`).
    nonisolated private static let allowed = Mutex(!CameraWarningLaw.forbidsWarnings(inCountry: Locale.current.region?.identifier))
    nonisolated static var enforcementWarningsAllowedNow: Bool { allowed.withLock { $0 } }

    /// Whether speed-camera and speed-trap warnings may be shown and spoken here. Observed by
    /// the settings and the map so they follow a border crossing.
    private(set) var allowsEnforcementWarnings: Bool = CameraWarningRegion.enforcementWarningsAllowedNow {
        didSet {
            guard mirrorsGlobal else { return }
            Self.allowed.withLock { $0 = allowsEnforcementWarnings }
            // A geocoder answer can close the gate between fixes: a warning already up goes now.
            NotificationCenter.default.post(name: Self.gateDidChange, object: nil)
        }
    }
    static let gateDidChange = Notification.Name("CameraWarningRegion.gateDidChange")
    /// True only when a geocoded answer in reach names a banned country, as opposed to the
    /// rectangles merely erring on the side of caution.
    private(set) var countryConfirmedBanned = false

    @ObservationIgnored private var answer: CameraWarningLaw.Answer?
    @ObservationIgnored private var lastFix: CLLocationCoordinate2D?
    /// Tests retain the abandoned task to wait for its late answer to be processed.
    @ObservationIgnored private(set) var lookup: Task<Void, Never>?
    @ObservationIgnored private var lastLookup: Date = .distantPast
    /// Reverse-geocodes a location to an ISO country code; nil for nowhere (at sea). Replaced in tests.
    @ObservationIgnored var lookUpCountry: @MainActor (CLLocation) async throws -> String? = CameraWarningRegion.appleCountry
    @ObservationIgnored var deviceRegion: () -> String? = { Locale.current.region?.identifier }
    /// The least time between two geocodes: 10 s after an answer (130 km/h covers 360 m, inside
    /// an answer's 1 km reach). Up to six a minute on a motorway inside a rectangle, above Apple's
    /// one-a-minute guidance for moving users; accepted so an answer never lapses at speed.
    @ObservationIgnored var minimumLookupInterval: TimeInterval = 10
    /// The wait after a failed (or empty, at sea) lookup, so a failing geocoder isn't hammered;
    /// cut to `minimumLookupInterval` while the current answer is about to run out.
    @ObservationIgnored var failedLookupBackoff: TimeInterval = 30
    /// A lookup still unanswered after this long is abandoned, so a hung request can't block the next.
    @ObservationIgnored var lookupTimeout: TimeInterval = 15
    /// Fixes vaguer than this are judged but never geocoded (a cell-tower fix at launch).
    static let maximumLookupAccuracyMetres: CLLocationAccuracy = 500
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored private var lastLookupFailed = false
    @ObservationIgnored private var lookupGeneration = 0

    /// Only the shared instance speaks for `enforcementWarningsAllowedNow`; one made in a test
    /// keeps its answer to itself.
    @ObservationIgnored private let mirrorsGlobal: Bool

    init(mirrorsGlobal: Bool = false) {
        self.mirrorsGlobal = mirrorsGlobal
    }

    /// Re-judges with a new fix, and asks the geocoder when the fix is `relookupMetres` from the
    /// last answer (or there is none) and inside a banned country's rectangle (outside them, the rectangles already
    /// say "allowed" and no request is made).
    /// Asked whatever the user's switches say: the Settings switch, its footer and speed-trap
    /// reporting all depend on the country.
    func update(with location: CLLocation) {
        let coordinate = location.coordinate
        guard CLLocationCoordinate2DIsValid(coordinate) else { return }
        lastFix = coordinate
        decide()
        guard CameraWarningLaw.mightBeInBannedCountry(coordinate),
              location.horizontalAccuracy >= 0,
              location.horizontalAccuracy <= Self.maximumLookupAccuracyMetres else { return }
        let sinceLast = now().timeIntervalSince(lastLookup)
        var abandoned = false
        if lookup != nil {
            guard sinceLast >= lookupTimeout else { return }
            lookup?.cancel()   // hung: abandon it; its late answer is ignored by generation
            lookup = nil
            lastLookupFailed = true
            abandoned = true   // asked again at once: the timeout already was the wait
        }
        let distanceFromAnswer = answer.map { $0.location.distance(from: location) }
        if let distanceFromAnswer, distanceFromAnswer <= CameraWarningLaw.relookupMetres { return }
        var wait = minimumLookupInterval
        if lastLookupFailed {
            // Retry soon if the current answer is nearly spent, else back off.
            // Only while it is still in reach: once spent, the rectangles decide and the
            // ordinary back-off applies.
            var nearlySpent = false
            if let answer, let distanceFromAnswer {
                let reach = CameraWarningLaw.reach(of: answer)
                nearlySpent = distanceFromAnswer >= reach - CameraWarningLaw.relookupMetres && distanceFromAnswer <= reach
            }
            wait = nearlySpent ? minimumLookupInterval : failedLookupBackoff
        }
        guard abandoned || sinceLast >= wait else { return }
        lastLookup = now()
        lookupGeneration += 1
        let generation = lookupGeneration
        let asked = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        lookup = Task { [weak self] in
            guard let self else { return }
            let country = try? await self.lookUpCountry(asked)
            guard generation == self.lookupGeneration, !Task.isCancelled else { return }
            self.lookup = nil
            guard let country else {
                self.lastLookupFailed = true
                // Failed: the rectangles keep deciding. Nowhere (nil without a throw) is also
                // left to them, which is the cautious reading near a coast.
                return
            }
            self.lastLookupFailed = false
            self.answer = .init(country: country.uppercased(), latitude: asked.coordinate.latitude,
                                longitude: asked.coordinate.longitude)
            self.decide()
        }
    }

    /// Waits for a lookup in flight (tests).
    func settle() async { await lookup?.value }

    private func decide() {
        let next = CameraWarningLaw.allowsWarnings(at: lastFix, answer: answer, deviceRegion: deviceRegion())
        if next != allowsEnforcementWarnings { allowsEnforcementWarnings = next }
        var confirmed = false
        if let answer, let lastFix {
            let here = CLLocation(latitude: lastFix.latitude, longitude: lastFix.longitude)
            confirmed = CameraWarningLaw.forbidsWarnings(inCountry: answer.country)
                && answer.location.distance(from: here) <= CameraWarningLaw.reach(of: answer)
        }
        if confirmed != countryConfirmedBanned { countryConfirmedBanned = confirmed }
    }

    private static func appleCountry(_ location: CLLocation) async throws -> String? {
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        nonisolated(unsafe) let pending = request
        let items = try await withTaskCancellationHandler {
            try await pending.mapItems
        } onCancel: {
            pending.cancel()
        }
        return items.first?.addressRepresentations?.region?.identifier
    }
}
