import MapKit
import Observation
import SwiftUI

@Observable
@MainActor
final class SearchViewModel {
    var queryText: String = "" {
        didSet { completerService.updateQuery(queryText) }
    }

    private(set) var selectedResult: SearchResult? {
        // Chosen on the phone with the car connected: the car offers the trip there too.
        didSet {
            // Any selection or dismiss outdates a building's address still being looked up.
            cancelBuildingLookup()
            if let selectedResult { CarHandoff.shared.post(name: selectedResult.title, coordinate: selectedResult.coordinate) }
        }
    }

    /// Finds a tapped building's address (`selectBuilding(at:)`).
    var buildingGeocoder: any BuildingGeocoder = AppleBuildingGeocoder()
    private var buildingLookup: Task<Void, Never>?
    /// Bumped by every newer selection, dismiss or map teardown, so an address that lands after
    /// one is dropped instead of opening a card over it.
    private var buildingToken = 0
    private(set) var isSearching = false
    private(set) var errorMessage: String?
    
    /// Tracks where the search was initiated so we can show "Search Here" when user pans away.
    var lastSearchCenter: CLLocationCoordinate2D?
    var showSearchHereButton = false
    /// The guide currently laid out on the map, and which of its stops is in focus.
    var activeGuide: ActiveGuide?
    var guideFocusID: String?

    /// Apple's completer hands back the same place more than once for a landmark (the building,
    /// its business listing, its observation deck), so the list showed "Empire State Building"
    /// three times. One row per title and address.
    var suggestions: [MKLocalSearchCompletion] {
        var seen = Set<String>()
        return completerService.suggestions.filter { seen.insert($0.title + "|" + $0.subtitle).inserted }
    }

    let recentsStore = RecentSearchesStore()
    let favoritesStore = FavoritesStore()
    let speechService = SpeechRecognitionService()
    let nearbyService = NearbyPlacesService()
    let discover = DiscoverViewModel()
    let guides = GuidesViewModel()
    let cityGuides = CityGuidesViewModel()
    let syncCoordinator: SyncCoordinator

    private let completerService = SearchCompleterService()
    private var lastRegionCenter: CLLocationCoordinate2D?
    private var regionUpdateTask: Task<Void, Never>?

    // MARK: Category browse

    /// Which category pill is showing results, if any. Tapping "Restaurants" in Apple Maps
    /// *browses* a category — it runs a real nearby search and lists what's around you. Ours
    /// used to just type the word into the search field, which handed it to the autocomplete
    /// completer instead, so you got literal name matches ("Restaurant Depot", a "Restaurants
    /// Zone" in Israel) with the keyboard still up rather than the restaurants near you.
    private(set) var activeCategory: String?
    /// SF Symbol for the map pins of the active category — a fork on a gas station would be
    /// worse than no icon.
    private(set) var categorySymbol = "mappin"
    /// Kept so "Search Here" can rerun the same category at the new map centre. The title alone
    /// isn't enough to search with — the Google place types are what the request actually needs.
    private var activeCategoryTypes: [String] = []
    private(set) var categoryResults: [DetailedPlace] = [] {
        didSet { categoryPins = categoryResults.compactMap { CategoryPin(place: $0) } }
    }
    /// The same hits, each paired with the `MKMapItem` its marker is selected by.
    ///
    /// Derived here rather than inside the map's content closure, because that closure re-runs
    /// on every location fix — a fix a second, minting twenty fresh `MKMapItem`s to draw twenty
    /// pins that haven't moved. Selection also compares map items, and a rebuilt item is a
    /// different object every time, so the map would have dropped the selection on the next fix.
    private(set) var categoryPins: [CategoryPin] = []
    private(set) var isLoadingCategory = false
    private(set) var categoryErrorMessage: String?

    private let placesService = GooglePlacesService()
    private var categoryTask: Task<Void, Never>?
    private let categorySearch: @MainActor ([String], CLLocationCoordinate2D) async throws -> [DetailedPlace]

    func photoURL(forCategoryResult place: DetailedPlace, maxWidthPx: Int = 200) -> URL? {
        guard let photo = place.photos?.first else { return nil }
        return placesService.photoURL(photoName: photo.name, maxWidthPx: maxWidthPx)
    }

    /// The next few photos after the thumbnail, for the strip under each result — Google Maps'
    /// "see the place before you tap it". Shelf-sized, and disk-cached like every other photo.
    func extraPhotoURLs(forCategoryResult place: DetailedPlace, limit: Int = 3, maxWidthPx: Int = 320) -> [URL] {
        (place.photos ?? []).dropFirst().prefix(limit).compactMap {
            placesService.photoURL(photoName: $0.name, maxWidthPx: maxWidthPx)
        }
    }

    /// Tapping the open category again closes it, matching how the rest of the card's toggles
    /// behave rather than stacking state.
    func browseCategory(
        title: String,
        symbol: String,
        includedTypes: [String],
        near coordinate: CLLocationCoordinate2D?
    ) {
        guard activeCategory != title else {
            clearCategory()
            return
        }
        guard let coordinate = coordinate ?? lastRegionCenter else {
            categoryErrorMessage = "Waiting for your location."
            return
        }
        categoryTask?.cancel()
        activeCategory = title
        activeCategoryTypes = includedTypes
        categorySymbol = symbol
        categoryResults = []
        categoryErrorMessage = nil
        lastSearchCenter = coordinate
        showSearchHereButton = false
        // Apple puts the category name in the field while browsing. Setting it here also feeds
        // the completer, but the category results take precedence over suggestions in the list,
        // and typing anything else drops the category (see SearchSheet's queryText onChange).
        queryText = title
        runCategorySearch(title: title, includedTypes: includedTypes, coordinate: coordinate)
    }

    /// "Search Here" for a category: the same query, re-centred, without the toggle-off behaviour
    /// `browseCategory` has when you tap an already-active pill.
    private func refreshActiveCategory(at coordinate: CLLocationCoordinate2D) {
        guard let title = activeCategory else { return }
        categoryTask?.cancel()
        lastSearchCenter = coordinate
        runCategorySearch(title: title, includedTypes: activeCategoryTypes, coordinate: coordinate)
    }

    private func runCategorySearch(title: String, includedTypes: [String], coordinate: CLLocationCoordinate2D) {
        isLoadingCategory = true
        categoryErrorMessage = nil
        categoryTask = Task {
            // A cancelled task may not have started yet, or may finish after its replacement.
            guard !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled { isLoadingCategory = false }
            }
            do {
                let places = try await categorySearch(includedTypes, coordinate)
                if Task.isCancelled { return }
                categoryResults = places.filtered(primarilyOf: includedTypes)
                if places.isEmpty {
                    categoryErrorMessage = "No \(title.lowercased()) found within 30 miles."
                }
            } catch {
                if Task.isCancelled { return }
                categoryErrorMessage = "Couldn't load nearby \(title.lowercased())."
            }
        }
    }

    func clearCategory(clearingQuery: Bool = false) {
        categoryTask?.cancel()
        if clearingQuery, queryText == activeCategory {
            queryText = ""
        }
        activeCategory = nil
        activeCategoryTypes = []
        categoryResults = []
        categoryErrorMessage = nil
        isLoadingCategory = false
    }

    // Explicit so `syncCoordinator` can wire itself into `favoritesStore`/`recentsStore` after
    // their own (default-valued) initializers have already run.
    init(categorySearch: (@MainActor ([String], CLLocationCoordinate2D) async throws -> [DetailedPlace])? = nil) {
        self.categorySearch = categorySearch ?? { types, coordinate in
            // Category chips are a list of names and pins, so Apple answers them for free.
            // Opening one still builds the full Google card (photos, rating, reviews, hours)
            // through `PlaceDetailViewModel.load`. Google's Pro Nearby Search only steps in
            // when Apple finds nothing — rural areas, odd categories.
            let apple = (try? await ApplePlacesService().searchNearby(
                includedTypes: types, coordinate: coordinate, radius: 5000, maxResults: 20
            )) ?? []
            if !apple.isEmpty || Task.isCancelled { return apple }
            let service = GooglePlacesService()
            let places = try await service.searchNearby(
                includedTypes: types, coordinate: coordinate, radius: 5000, maxResults: 20
            )
            // Outside a city 5 km can be empty fields. Widen once, to Google's 50 km maximum,
            // so a rural search still finds the nearest town instead of a dead end.
            guard places.isEmpty, !Task.isCancelled else { return places }
            return try await service.searchNearby(
                includedTypes: types, coordinate: coordinate, radius: 50_000, maxResults: 20
            )
        }
        syncCoordinator = SyncCoordinator(favoritesStore: favoritesStore, recentsStore: recentsStore)
    }

    /// `movedByHand` is false while the app itself is moving the map (flying to a place,
    /// following a drive); only a person dragging the map away earns a "Search Here".
    func updateSearchRegion(_ region: MKCoordinateRegion, movedByHand: Bool = true) {
        // While searching near you, the map's region is kept for the switch back rather than
        // pulling the search away from you.
        if searchesNearMe {
            mapRegionBeforeNearMe = region
            return
        }
        lastRegion = region
        completerService.updateRegion(region)
        let newCenter = region.center
        if let last = lastSearchCenter {
            let distance = CLLocation(latitude: last.latitude, longitude: last.longitude)
                .distance(from: CLLocation(latitude: newCenter.latitude, longitude: newCenter.longitude))
            // Only once there's an actual place-anchored search on screen — a selected result
            // or a browsed category — not just because there's leftover text in the search
            // field. That text sat in the field for browsing too (`queryText = title` above),
            // so this used to pop up on any 400m pan whether or not you'd actually searched
            // anything, which is not what Apple's own "Search Here" does.
            if movedByHand, distance > 400 && (selectedResult != nil || activeCategory != nil) {
                showSearchHereButton = true
            }
        }
        lastRegionCenter = newCenter

        // Settle for a beat before asking for nearby points of interest. A pan fires this
        // continuously, and every intermediate region was starting its own `MKLocalSearch` only to
        // be thrown away by the next one. Nothing billed is saved here — that lookup is Apple's,
        // not Google's — but it stops a drag across the city from queueing dozens of searches.
        regionUpdateTask?.cancel()
        regionUpdateTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await nearbyService.refresh(around: region)
        }
    }
    
    /// Where search looks: around the map (the default) or around you, picked from the search
    /// page's area button. Useful once the map has been panned somewhere else.
    private(set) var searchesNearMe = false
    private var lastRegion: MKCoordinateRegion?
    private var mapRegionBeforeNearMe: MKCoordinateRegion?

    func setSearchesNearMe(_ nearMe: Bool, location: CLLocationCoordinate2D?) {
        guard nearMe != searchesNearMe else { return }
        if nearMe {
            guard let location else { return }
            mapRegionBeforeNearMe = lastRegion
            let region = MKCoordinateRegion(center: location, latitudinalMeters: 5000, longitudinalMeters: 5000)
            updateSearchRegion(region, movedByHand: false)
            searchesNearMe = true
        } else {
            searchesNearMe = false
            if let region = mapRegionBeforeNearMe { updateSearchRegion(region, movedByHand: false) }
            mapRegionBeforeNearMe = nil
        }
        if activeCategory != nil, let center = lastRegionCenter { refreshActiveCategory(at: center) }
        Task { [weak self] in
            guard let self, let center = self.lastRegionCenter else { return }
            await self.discover.loadIfNeeded(around: center)
        }
    }

    func searchInCurrentRegion(center: CLLocationCoordinate2D) {
        showSearchHereButton = false
        if activeCategory != nil {
            // The one case with an actual query to rerun: browsing a category, re-centred.
            // A single selected place has nothing to search again — it's already the one result.
            refreshActiveCategory(at: center)
        } else {
            lastSearchCenter = center
        }
        if let region = lastRegionCenter {
            let mkRegion = MKCoordinateRegion(center: region, latitudinalMeters: 5000, longitudinalMeters: 5000)
            updateSearchRegion(mkRegion)
        }
    }

    /// `fallback` is for callers with no map behind them (the Discover tab): the map's own centre
    /// wins when there is one, so the shelves match what Explore is showing.
    func loadDiscover(fallback: CLLocationCoordinate2D? = nil) {
        guard let center = lastRegionCenter ?? fallback else { return }
        Task { await discover.loadIfNeeded(around: center) }
        Task { await guides.loadIfNeeded(around: center) }
        Task { await cityGuides.loadIfNeeded(around: center) }
    }

    func toggleVoiceSearch() async {
        if speechService.isRecording {
            speechService.stop()
        } else {
            queryText = ""
            await speechService.start()
        }
    }

    func select(_ completion: MKLocalSearchCompletion) async {
        isSearching = true
        errorMessage = nil
        defer { isSearching = false }

        let request = MKLocalSearch.Request(completion: completion)
        let search = MKLocalSearch(request: request)
        do {
            let response = try await search.start()
            if let item = response.mapItems.first {
                selectResult(SearchResult(mapItem: item))
            } else {
                errorMessage = "No results found."
            }
        } catch {
            errorMessage = "Couldn't find that place. Try again."
        }
    }

    func selectResult(_ result: SearchResult) {
        selectedResult = result
        lastSearchCenter = result.coordinate
        showSearchHereButton = false
        recentsStore.add(result)
        queryText = result.title
    }

    func selectRecent(_ recent: RecentSearch) {
        selectedResult = syntheticResult(title: recent.title, coordinate: recent.coordinate)
        queryText = recent.title
    }

    func selectFavorite(_ favorite: FavoritePlace) {
        // Deliberately searches by `favorite.title` (the real place name), not `displayTitle` —
        // a custom nickname like "Mom's House" would go straight into Google's text search and
        // fail to resolve. The nickname is a label for browsing the Favorites list, not a query.
        selectedResult = syntheticResult(title: favorite.title, coordinate: favorite.coordinate)
        queryText = favorite.title
    }

    /// The parked-car pin is a place like any other once selected: a card, directions, walking.
    func selectParkedCar(_ car: ParkedCar) {
        selectedResult = syntheticResult(title: "Parked Car", coordinate: car.coordinate)
        queryText = "Parked Car"
    }

    /// Lays a guide out on the map; `place` is the stop to start on (the first by default).
    func showGuide(_ guide: ActiveGuide, focusing place: DetailedPlace? = nil) {
        activeGuide = guide
        guideFocusID = (place ?? guide.stops.first?.place)?.id
    }

    func closeGuide() {
        activeGuide = nil
        guideFocusID = nil
    }

    func selectDiscover(_ place: DetailedPlace) {
        guard let coordinate = place.coordinate, let name = place.displayName?.text else { return }
        let result = syntheticResult(title: name, coordinate: coordinate)
        selectedResult = result
        recentsStore.add(result)
        queryText = name
    }

    /// Opens the place card for one of *our* markers — the search-result pin, or a pin from a
    /// category browse.
    ///
    /// The map hands back the `MKMapItem` the marker was built from, which already carries the
    /// name and coordinate the Google details lookup keys off, so this costs nothing extra.
    func selectMapItem(_ item: MKMapItem, keepsCamera: Bool = false) {
        guard !justClosedACard else { return }
        // Nothing to call it: no card, rather than "Unknown Place" in the card, Recents and
        // the search field.
        // (MapKit calls an item it has no name for "Unknown Location".)
        guard let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, name != "Unknown Location" else { return }
        show(SearchResult(mapItem: item, keepsCamera: keepsCamera))
    }

    private func show(_ result: SearchResult) {
        selectedResult = result
        lastSearchCenter = result.coordinate
        showSearchHereButton = false
        // An address reopened from Recents would go through Google's lookup: kept out.
        if !result.isAddress { recentsStore.add(result) }
        queryText = result.title
    }

    /// A building on the map was tapped: its card is its address, once the address is found.
    /// Nothing opens when none is (a light haptic says the tap was heard): a nameless card would
    /// be "Unknown Place", and its Google lookup a billed request for nothing.
    func selectBuilding(at coordinate: CLLocationCoordinate2D) {
        // At tap time: the touch that closed a card can land on the building under its X.
        guard !justClosedACard else { return }
        cancelBuildingLookup()
        let token = buildingToken
        let geocoder = buildingGeocoder
        let timeout = buildingLookupTimeout
        buildingLookup = Task { [weak self] in
            let found = await Self.lookUp(coordinate, with: geocoder, timeout: timeout)
            guard let self, !Task.isCancelled, self.buildingToken == token, !self.justClosedACard else { return }
            self.buildingLookup = nil
            guard let item = MapboxTapSelection.buildingItem(at: coordinate, found: found) else {
                Haptics.warning()
                return
            }
            self.show(SearchResult(mapItem: item, isAddress: true, keepsCamera: true))
        }
    }

    /// How long a building's address may take before the tap is given up on.
    var buildingLookupTimeout: Duration = .seconds(3)

    /// The geocoder's answer, or nil once `timeout` passes; the lookup is cancelled either way.
    nonisolated static func lookUp(_ coordinate: CLLocationCoordinate2D, with geocoder: any BuildingGeocoder,
                                   timeout: Duration) async -> BuildingAddress? {
        await withTaskGroup(of: BuildingAddress??.self) { group in
            group.addTask { .some(await geocoder.address(at: coordinate)) }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return .none
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? nil
        }
    }

    /// Drops a building lookup on its way: a newer selection, a dismiss, the map going away.
    func cancelBuildingLookup() {
        buildingToken += 1
        buildingLookup?.cancel()
        buildingLookup = nil
    }

    /// Opens the place card for a POI the user tapped directly on the map, exactly as if they
    /// had searched for it — Google details are then loaded from the name + coordinate.
    func selectMapFeature(_ feature: MapFeature) {
        guard !justClosedACard else { return }
        let title = feature.title ?? "Dropped Pin"
        let result = syntheticResult(title: title, coordinate: feature.coordinate)
        selectedResult = result
        if feature.title != nil { recentsStore.add(result) }
        queryText = title
    }

    /// When the last card was closed. The same touch that closes a card can also land on a
    /// pin or a store name lying under the card's X (after Directions the place's own pin
    /// often sits right there), and the map would open that place again in the same instant:
    /// the X lit up and the card stayed. A map tap this soon after a close is that touch.
    private var selectionClearedAt = Date.distantPast
    nonisolated static let reselectGuardSeconds: TimeInterval = 0.4
    private var justClosedACard: Bool {
        Self.isWithinReselectGuard(clearedAt: selectionClearedAt, now: Date())
    }
    nonisolated static func isWithinReselectGuard(clearedAt: Date, now: Date) -> Bool {
        let elapsed = now.timeIntervalSince(clearedAt)
        return elapsed >= 0 && elapsed < reselectGuardSeconds
    }

    func clearSelection() {
        selectionClearedAt = Date()
        // Panning away sets this; without clearing it here the pill stayed on screen forever
        // once you dismissed the search that raised it.
        showSearchHereButton = false
        selectedResult = nil
        clearCategory()
    }

    private func syntheticResult(title: String, coordinate: CLLocationCoordinate2D) -> SearchResult {
        let placemark = MKPlacemark(coordinate: coordinate)
        let mapItem = MKMapItem(placemark: placemark)
        mapItem.name = title
        return SearchResult(mapItem: mapItem)
    }
}

/// A category-browse hit paired with the map item its pin is selected by.
///
/// `DetailedPlace` is Google's record and has no `MKMapItem` in it; the map needs one, because
/// selection on a MapKit map is by map item and that's what makes our own pins tappable at all.
/// The two are kept together so the tap can go straight back to the Google place it came from.
struct CategoryPin: Identifiable {
    let place: DetailedPlace
    let mapItem: MKMapItem

    var id: String { place.id }
    var coordinate: CLLocationCoordinate2D { mapItem.placemark.coordinate }

    /// Nil for a hit Google returned without coordinates — there's nowhere to put the pin.
    init?(place: DetailedPlace) {
        guard let coordinate = place.coordinate else { return nil }
        self.place = place
        let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        item.name = place.displayName?.text ?? "Place"
        self.mapItem = item
    }
}
